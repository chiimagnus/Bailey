import CryptoKit
import Darwin
import Foundation

/// Completed paths and independent failures from one local file transfer batch.
nonisolated struct LocalFileTransferResult: Sendable {
    var copied: [String] = []
    var moved: [(source: String, destination: String)] = []
    var copiedWithoutRemoval: [(source: String, destination: String, retainedAt: String)] = []
    var failures: [String] = []
}

nonisolated enum LocalFileTransferOutcome: Sendable {
    case copied(String)
    case moved(String)
    case copiedPair(String)
    case movedPair(String)
    case copiedWithoutRemoval(destination: String, retainedAt: String)
    case unchanged
}

/// Absolute, normalized POSIX paths; the filesystem root is its own separator.
nonisolated enum LocalPathScope {
    static func contains(_ path: String, in directory: String) -> Bool {
        guard !directory.isEmpty else { return false }
        return path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
    }

    /// Normalize spelling without consulting the local filesystem. Foundation's
    /// standardizingPath changes existing /private/tmp paths into /tmp aliases
    /// and can even do so for paths belonging to a remote workspace.
    static func lexicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == ".." { if !parts.isEmpty { parts.removeLast() } }
            else if part != "." { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    // FSEvents uses physical paths, including /private/var, which Foundation
    // may shorten to /var even when resolving symbolic links.
    static func physicalPath(_ root: String) -> String {
        root.withCString { source in
            guard let resolved = Darwin.realpath(source, nil) else { return root }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

    /// After a move, resolve surviving ancestors rather than the now-missing old leaf.
    static func resolvedPath(_ path: String) -> String {
        var url = URL(fileURLWithPath: path)
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            guard parent != url else { break }
            missing.append(url.lastPathComponent)
            url = parent
        }
        return missing.reversed().reduce(url.resolvingSymlinksInPath()) {
            $0.appendingPathComponent($1)
        }.path
    }
}


/// The directory entry's identity at a specific point in time, without following links.
nonisolated struct LocalFileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let mode: UInt16
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64

    func refersToSameEntry(as other: Self) -> Bool {
        device == other.device && inode == other.inode && (mode & UInt16(S_IFMT)) == (other.mode & UInt16(S_IFMT))
    }

    static func read(_ path: String) -> Self? {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Self(info)
    }

    fileprivate init(_ info: Darwin.stat) {
        device = UInt64(truncatingIfNeeded: info.st_dev)
        inode = UInt64(truncatingIfNeeded: info.st_ino)
        mode = UInt16(info.st_mode)
        size = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }
}

/// The Mac's own disk and process table. Wraps exactly the calls the panels
/// made inline before the seam existed.
///
/// Publication coordination is process-wide; the backend is `Sendable` and its `@concurrent`
/// methods run off the main actor even when a main-actor model awaits them.
nonisolated final class LocalWorkspaceBackend: WorkspaceBackend {
    static let shared = LocalWorkspaceBackend()
    // Serialize Bailey conditional commits, not preparation or independent reads.
    private static let publicationLock = NSLock()
    private let beforeConditionalPublication: (@Sendable (String) throws -> Void)?

    init(beforeConditionalPublication: (@Sendable (String) throws -> Void)? = nil) {
        self.beforeConditionalPublication = beforeConditionalPublication
    }

    // MARK: - Files

    @concurrent func list(directory: String) async throws -> [WorkspaceEntry] {
        guard !directory.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
        func readError() -> NSError {
            NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: directory])
        }
        guard let handle = opendir(directory) else { throw readError() }
        defer { closedir(handle) }
        let descriptor = dirfd(handle)
        let fileManager = FileManager.default
        var entries: [WorkspaceEntry] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(handle) else {
                if errno != 0 { throw readError() }
                return entries
            }
            let length = Int(entry.pointee.d_namlen)
            let type = Int32(entry.pointee.d_type)
            let value: WorkspaceEntry? = withUnsafePointer(to: &entry.pointee.d_name) { buffer in
                buffer.withMemoryRebound(to: CChar.self, capacity: length + 1) { name in
                    if name[0] == 46 && (length == 1 || (length == 2 && name[1] == 46)) { return nil }
                    let text = fileManager.string(withFileSystemRepresentation: name, length: length)
                    var isSymlink = type == DT_LNK
                    var isDirectory = type == DT_DIR
                    var info = Darwin.stat()
                    // APFS supplies the type in each directory entry. Other
                    // filesystems may require a metadata read; only links
                    // need to inspect their target to determine expandability.
                    if type == DT_UNKNOWN && fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                        isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
                        isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
                    }
                    if isSymlink {
                        isDirectory = fstatat(descriptor, name, &info, 0) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
                    }
                    return WorkspaceEntry(name: text, isDirectory: isDirectory, isSymlink: isSymlink)
                }
            }
            if let value { entries.append(value) }
        }
    }

    @concurrent func stat(path: String) async throws -> WorkspaceStat? {
        Self.statSync(path)
    }

    @concurrent func readSymlinkDestination(path: String) async throws -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    @concurrent func read(path: String, maxBytes: Int) async throws -> Data {
        try Self.readSync(path: path, maxBytes: maxBytes)
    }

    @concurrent func readPrefix(path: String, maxBytes: Int) async throws -> Data {
        try Self.readSync(path: path, maxBytes: maxBytes, prefixOnly: true)
    }

    @concurrent func read(path: String, maxBytes: Int, confinedTo directory: String, prefixOnly: Bool = false) async throws -> Data {
        let (candidate, root) = try Self.confinedCandidate(path, in: directory)
        return try Self.readSync(path: candidate, maxBytes: maxBytes, confinedTo: root, prefixOnly: prefixOnly)
    }

    /// Capture a large preview without reading the original twice or retaining a heap copy.
    @concurrent func readMappedSnapshot(
        path: String, confinedTo directory: String?, maxBytes: Int,
        prefixCount: Int, acceptsPrefix: @Sendable (Data) -> Bool
    ) async throws -> (data: Data, version: WorkspaceFileVersion)? {
        let scope = try directory.map { try Self.confinedCandidate(path, in: $0) }
        let input = try Self.openForReading(scope?.candidate ?? path)
        defer { try? input.close() }
        if let scope, try !LocalPathScope.contains(Self.pathOfOpenFile(input), in: scope.root) {
            throw CocoaError(.fileReadNoPermission)
        }
        let before = LocalFileIdentity(try Self.regularFileStat(input))
        let prefix = try Self.readBytes(from: input, fileLength: UInt64(before.size),
                                        maxBytes: prefixCount, prefixOnly: true)
        guard acceptsPrefix(prefix) else { return nil }
        guard before.size <= maxBytes else { throw WorkspaceError.tooLarge }

        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("Bailey-Document-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let snapshot = folder.appendingPathComponent("snapshot")
        guard manager.createFile(atPath: snapshot.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: snapshot)
        defer { try? output.close() }
        var digest = SHA256()
        try output.write(contentsOf: prefix)
        digest.update(data: prefix)
        let byteCount = Int(before.size)
        try Self.readBlocks(from: input, count: byteCount - prefix.count, earlyEOF: WorkspaceError.changedExternally) {
            try output.write(contentsOf: $0)
            digest.update(data: $0)
        }
        try output.close()
        try Task.checkCancellation()
        guard LocalFileIdentity(try Self.regularFileStat(input)) == before,
              let current = try? Self.canonicalPath(path),
              LocalFileIdentity.read(current) == before else { throw WorkspaceError.changedExternally }
        if let scope, !LocalPathScope.contains(current, in: scope.root) { throw CocoaError(.fileReadNoPermission) }

        // Unlink the private file before returning; the mapping owns the accepted bytes.
        let bytes = try Data(contentsOf: snapshot, options: .alwaysMapped)
        return (bytes, WorkspaceFileVersion(byteCount: byteCount, digest: digest.finalize()))
    }

    @concurrent func revalidatePreviewFile(
        _ path: String, maxBytes: Int, confinedTo directory: String, previous: ReadableFile?
    ) async throws -> (data: Data?, file: ReadableFile) {
        try Task.checkCancellation()
        let scope = try Self.confinedCandidate(path, in: directory)
        let handle = try Self.openForReading(scope.candidate)
        defer { try? handle.close() }
        let file = try Self.previewFileStamp(handle, requested: path, directory: directory, scope: scope)
        let length = UInt64(file.identity.size)
        guard maxBytes >= 0, maxBytes < .max, length <= UInt64(maxBytes) else {
            throw WorkspaceError.tooLarge
        }
        if let previous, file.hasSameData(as: previous) { return (nil, file) }

        let data = try Self.readBytes(from: handle, fileLength: length, maxBytes: maxBytes, prefixOnly: false)
        let after = try Self.previewFileStamp(handle, requested: path, directory: directory, scope: scope)
        // The stamp and the bytes must describe the same authorized descriptor.
        guard file.hasSameData(as: after) else { throw WorkspaceError.changedExternally }
        return (data, after)
    }

    private static func previewFileStamp(
        _ handle: FileHandle, requested path: String, directory: String, scope: (candidate: String, root: String)
    ) throws -> ReadableFile {
        let opened = try pathOfOpenFile(handle)
        guard LocalPathScope.contains(opened, in: scope.root) else { throw CocoaError(.fileReadNoPermission) }
        let identity = LocalFileIdentity(try regularFileStat(handle))
        if opened != scope.candidate {
            // Darwin may report a different hard-link name for the same descriptor.
            // Accept its bytes only while the original name still identifies this file.
            let current = try confinedCandidate(path, in: directory)
            guard current == scope, LocalFileIdentity.read(scope.candidate) == identity else {
                throw WorkspaceError.changedExternally
            }
        }
        return ReadableFile(path: scope.candidate, identity: identity, dataGeneration: dataGeneration(of: handle))
    }

    @concurrent func confinedFilePath(_ path: String, in directory: String) async throws -> String {
        let (candidate, root) = try Self.confinedCandidate(path, in: directory)
        let resolved = try Self.readableFile(at: candidate, confinedTo: root).path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return (directory as NSString).appendingPathComponent(String(resolved.dropFirst(prefix.count)))
    }

    private static func confinedCandidate(_ path: String, in directory: String) throws
        -> (candidate: String, root: String) {
        let root = try canonicalPath(directory)
        let candidate = try canonicalPath(path)
        guard LocalPathScope.contains(candidate, in: root) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return (candidate, root)
    }

    private static func canonicalPath(_ path: String) throws -> String {
        guard !path.utf8.contains(0) else { throw CocoaError(.fileReadNoPermission) }
        guard let resolved = realpath(path, nil) else {
            // A dangling link or unreadable directory is not an absent
            // filename: the navigation suffix fallback must not bypass it.
            if errno == ENOENT {
                var entry = Darwin.stat()
                if lstat(path, &entry) != 0, errno == ENOENT { throw WorkspaceError.notFound }
            }
            throw CocoaError(.fileReadNoPermission)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    struct ReadableFile: Sendable {
        let path: String
        let identity: LocalFileIdentity
        let dataGeneration: UInt32?

        func hasSameData(as other: Self) -> Bool {
            guard path == other.path else { return false }
            guard let dataGeneration, let next = other.dataGeneration else {
                return identity == other.identity
            }
            return dataGeneration == next && identity.refersToSameEntry(as: other.identity)
                && identity.mode == other.identity.mode && identity.size == other.identity.size
                && identity.modifiedSeconds == other.identity.modifiedSeconds
                && identity.modifiedNanoseconds == other.identity.modifiedNanoseconds
        }
    }

    static func readableFile(at path: String, includingDataGeneration: Bool = false,
                             confinedTo directory: String? = nil) throws -> ReadableFile {
        try Task.checkCancellation()
        let scope = try directory.map { try confinedCandidate(path, in: $0) }
        let handle = try openForReading(scope?.candidate ?? path)
        defer { try? handle.close() }
        let resolved = try pathOfOpenFile(handle)
        if let scope, !LocalPathScope.contains(resolved, in: scope.root) {
            throw CocoaError(.fileReadNoPermission)
        }
        let info = try regularFileStat(handle)
        return ReadableFile(path: resolved, identity: LocalFileIdentity(info),
                            dataGeneration: includingDataGeneration ? dataGeneration(of: handle) : nil)
    }

    private static func dataGeneration(of handle: FileHandle) -> UInt32? {
        // getattrlist(2): a nonzero generation tracks data changes to this entry, not its xattrs.
        // Unsupported filesystems and mapped files can return no usable generation.
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(ATTR_CMN_GEN_COUNT)
        var result = (length: UInt32(0), generation: UInt32(0))
        guard fgetattrlist(handle.fileDescriptor, &attrs, &result, MemoryLayout.size(ofValue: result),
                           UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0,
              result.length == MemoryLayout.size(ofValue: result), result.generation != 0 else { return nil }
        return result.generation
    }

    private static func openForReading(_ path: String) throws -> FileHandle {
        guard !path.utf8.contains(0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        // Nonblocking open is necessary *before* fstat: a FIFO must never wait
        // for an unrelated writer before we can reject its file type.
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { throw WorkspaceError.notFound }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func pathOfOpenFile(_ handle: FileHandle) throws -> String {
        var resolved = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &resolved) != -1 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return String(decoding: resolved.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func regularFileStat(_ handle: FileHandle) throws -> Darwin.stat {
        var info = Darwin.stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        }
        guard info.st_size >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        return info
    }

    private static func readSync(path: String, maxBytes: Int, confinedTo root: String? = nil,
                                 prefixOnly: Bool = false) throws -> Data {
        try Task.checkCancellation()
        guard maxBytes >= 0, maxBytes < .max else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let handle = try openForReading(path)
        defer { try? handle.close() }
        if let root, try !LocalPathScope.contains(pathOfOpenFile(handle), in: root) {
            throw CocoaError(.fileReadNoPermission)
        }
        let info = try regularFileStat(handle)
        return try readBytes(from: handle, fileLength: UInt64(info.st_size), maxBytes: maxBytes, prefixOnly: prefixOnly)
    }

    private static func readBytes(from handle: FileHandle, fileLength: UInt64, maxBytes: Int,
                                  prefixOnly: Bool) throws -> Data {
        guard prefixOnly || fileLength <= UInt64(maxBytes) else { throw WorkspaceError.tooLarge }
        let length = Int(min(fileLength, UInt64(maxBytes)))
        let data = try readOwnedBytes(from: handle.fileDescriptor, count: length)
        // A changed length invalidates the read; never return a partial or
        // mixed-length file as if it were the accepted full document.
        let after = try regularFileStat(handle)
        guard prefixOnly || UInt64(after.st_size) <= UInt64(maxBytes) else { throw WorkspaceError.tooLarge }
        guard UInt64(after.st_size) == fileLength else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))
        }
        return data
    }

    private static func readOwnedBytes(from descriptor: Int32, count: Int) throws -> Data {
        func fill(_ bytes: UnsafeMutableRawBufferPointer) throws {
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                let read = Darwin.read(descriptor, bytes.baseAddress!.advanced(by: offset),
                                       min(65_536, bytes.count - offset))
                if read > 0 {
                    offset += read
                } else {
                    let error = read == 0 ? EIO : errno
                    if error == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
                }
            }
        }

        guard count >= 1 << 20 else {
            var bytes = Data(count: count)
            try bytes.withUnsafeMutableBytes { try fill($0) }
            return bytes
        }
        // Large temporary reads return their pages with the last Data owner.
        // Anonymous memory keeps the accepted bytes independent of the live file.
        let address = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
        guard let address, address != MAP_FAILED else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            try fill(UnsafeMutableRawBufferPointer(start: address, count: count))
            return Data(bytesNoCopy: address, count: count, deallocator: .unmap)
        } catch {
            munmap(address, count)
            throw error
        }
    }

    /// Only callers' final bytes, checksums or files survive a block. Foundation
    /// bridges each FileHandle read through NSData; keep that lifetime bounded.
    private static func readBlocks(from handle: FileHandle, count: Int,
                                   earlyEOF: @autoclosure () -> any Error,
                                   consume: (Data) throws -> Void) throws {
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            let read = try autoreleasepool {
                guard let block = try handle.read(upToCount: min(65_536, remaining)), !block.isEmpty else {
                    throw earlyEOF()
                }
                try consume(block)
                return block.count
            }
            remaining -= read
        }
    }

    @concurrent func write(path: String, data: Data) async throws {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Exchange retains the displaced entry for conflict verification. It is
    /// not a filesystem CAS, especially against writers with an open descriptor.
    @concurrent func write(path: String, data: Data,
                           ifUnchanged version: WorkspaceFileVersion) async throws {
        try Self.writeStaged(path: path, data: data, ifUnchanged: version,
                             beforeConditionalPublication: beforeConditionalPublication)
    }

    @concurrent func writeNewFile(path: String, data: Data) async throws {
        try Self.writeStaged(path: path, data: data, ifUnchanged: nil)
    }

    nonisolated struct ExportSource: Sendable {
        let path: String
        let directory: String?
        let acceptedFile: ReadableFile
        let version: WorkspaceFileVersion
    }

    @concurrent static func captureExportSource(at path: String, confinedTo directory: String?,
                                                version: WorkspaceFileVersion) async throws -> ExportSource {
        let file = try readableFile(at: path, confinedTo: directory)
        guard file.identity.size == version.byteCount else { throw WorkspaceError.changedExternally }
        return ExportSource(path: path, directory: directory, acceptedFile: file, version: version)
    }

    static func validateExportSource(_ source: ExportSource) throws {
        let opened = try readableFile(at: source.path, confinedTo: source.directory)
        guard opened.path == source.acceptedFile.path,
              opened.identity.refersToSameEntry(as: source.acceptedFile.identity) else {
            throw WorkspaceError.changedExternally
        }
        _ = try verifyCurrentVersion(path: opened.path, expected: source.version)
        let current = try readableFile(at: source.path, confinedTo: source.directory)
        guard current.path == opened.path, current.identity == opened.identity else {
            throw WorkspaceError.changedExternally
        }
    }

    /// Pins the directory selected in a save panel. The final rename can
    /// never follow a pathname that an independent writer redirected.
    nonisolated final class NewFileDestination: Sendable {
        fileprivate let parent: String
        fileprivate let name: String
        fileprivate let descriptor: Int32
        fileprivate let identity: LocalFileIdentity

        fileprivate init(parent: String, name: String, descriptor: Int32, identity: LocalFileIdentity) {
            self.parent = parent
            self.name = name
            self.descriptor = descriptor
            self.identity = identity
        }

        deinit { _ = Darwin.close(descriptor) }
    }

    static func captureNewFileDestination(_ url: URL) throws -> NewFileDestination {
        let name = url.lastPathComponent
        let parent = url.deletingLastPathComponent().path
        guard url.isFileURL, url.host == nil || url.host == "localhost",
              !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.utf8.contains(0), !parent.utf8.contains(0) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let fd = parent.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK) }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        do {
            var info = Darwin.stat()
            guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let identity = LocalFileIdentity(info)
            if name.withCString({ fstatat(fd, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 {
                throw CocoaError(.fileWriteFileExists)
            }
            guard errno == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return NewFileDestination(parent: parent, name: name, descriptor: fd, identity: identity)
        } catch {
            _ = Darwin.close(fd)
            throw error
        }
    }

    @concurrent func writeNewFile(to destination: NewFileDestination, data: Data,
                                  validateSource: @Sendable () throws -> Void) async throws {
        try Task.checkCancellation()
        let directory = destination.descriptor
        let temporary = ".bailey-export-" + UUID().uuidString
        let fd = temporary.withCString {
            openat(directory, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer {
            if !published { _ = temporary.withCString { unlinkat(directory, $0, 0) } }
        }
        try output.write(contentsOf: data)
        try output.synchronize()
        try output.close()
        try Self.publicationLock.withLock {
            try validateSource()
            try Task.checkCancellation()
            var current = Darwin.stat()
            guard destination.parent.withCString({ fstatat(AT_FDCWD, $0, &current, 0) }) == 0,
                  destination.identity.refersToSameEntry(as: LocalFileIdentity(current)) else {
                throw WorkspaceError.changedExternally
            }
            let result = temporary.withCString { from in
                destination.name.withCString { to in renameatx_np(directory, from, directory, to, UInt32(RENAME_EXCL)) }
            }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            published = true
        }
    }

    /// A file chosen for export. Existing bytes and entry identity are captured
    /// before the replacement confirmation, not when the rendered data is ready.
    nonisolated struct ImageExportTarget: Sendable {
        let path: String
        let identity: LocalFileIdentity?
        let version: WorkspaceFileVersion?

        var replacesExistingFile: Bool { identity != nil }
    }

    @concurrent func prepareImageExport(path: String, protecting source: String?) async throws -> ImageExportTarget {
        let destination = try Self.exportPath(path)
        try ImageAnnotationSidecar.requireUnpairedLocal(destination)
        let identity = LocalFileIdentity.read(destination)
        if let source {
            let original = try Self.canonicalPath(source)
            guard original != destination, let originalIdentity = LocalFileIdentity.read(original),
                  identity?.refersToSameEntry(as: originalIdentity) != true else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        if let identity {
            guard identity.mode & UInt16(S_IFMT) == UInt16(S_IFREG) else {
                throw CocoaError(.fileWriteFileExists)
            }
            let bytes = try Self.readSync(path: destination, maxBytes: FileTab.maxImageBytes)
            guard LocalFileIdentity.read(destination) == identity else { throw WorkspaceError.changedExternally }
            return ImageExportTarget(path: destination, identity: identity, version: WorkspaceFileVersion(data: bytes))
        }
        var info = Darwin.stat()
        guard lstat(destination, &info) != 0, errno == ENOENT else {
            throw WorkspaceError.changedExternally
        }
        return ImageExportTarget(path: destination, identity: nil, version: nil)
    }

    private static func exportPath(_ path: String) throws -> String {
        guard !path.utf8.contains(0) else { throw CocoaError(.fileWriteInvalidFileName) }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let parent = try canonicalPath(url.deletingLastPathComponent().path)
        return (parent as NSString).appendingPathComponent(url.lastPathComponent)
    }

    @concurrent func writeImageExport(_ target: ImageExportTarget, to path: String, data: Data) async throws {
        guard try Self.exportPath(path) == target.path else { throw WorkspaceError.changedExternally }
        try Self.writeStaged(path: target.path, data: data, ifUnchanged: target.version, exportTarget: target,
                             beforeConditionalPublication: beforeConditionalPublication)
    }

    private static func writeStaged(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion?,
                                    exportTarget: ImageExportTarget? = nil,
                                    beforeConditionalPublication: (@Sendable (String) throws -> Void)? = nil) throws {
        try Task.checkCancellation()
        guard !path.utf8.contains(0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        if let target = exportTarget, LocalFileIdentity.read(path) != target.identity {
            throw WorkspaceError.changedExternally
        }
        if let version { _ = try Self.verifyCurrentVersion(path: path, expected: version) }
        // Fixed sibling name: a valid 255-byte filename must not overflow NAME_MAX.
        let parent = (path as NSString).deletingLastPathComponent
        var template = Array((parent + "/.bailey-save.XXXXXXXX").utf8CString)
        guard template.withUnsafeMutableBufferPointer({
            Darwin.mkdtemp($0.baseAddress)
        }) != nil else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let stage = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) },
                           as: UTF8.self)
        let item = stage + "/item"
        var ownsStage = true
        defer {
            if ownsStage {
                _ = unlink(item)
                _ = rmdir(stage)
            }
        }
        try data.write(to: URL(fileURLWithPath: item), options: .withoutOverwriting)
        _ = try Self.verifyCurrentVersion(path: item, expected: WorkspaceFileVersion(data: data))
        let stagedHandle = try FileHandle(forReadingFrom: URL(fileURLWithPath: item))
        try stagedHandle.synchronize()
        try stagedHandle.close()
        try Self.publicationLock.withLock {
            try Task.checkCancellation()
            let status: Int32
            if let target = exportTarget {
                guard try Self.canonicalPath(parent) == parent,
                      LocalFileIdentity.read(path) == target.identity else {
                    throw WorkspaceError.changedExternally
                }
                try ImageAnnotationSidecar.requireUnpairedLocal(path)
            }
            if let version {
                let originalMode = try Self.verifyCurrentVersion(path: path, expected: version)
                if let originalMode {
                    guard chmod(item, mode_t(originalMode)) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
                if let target = exportTarget {
                    guard LocalFileIdentity.read(path) == target.identity else { throw WorkspaceError.changedExternally }
                    try ImageAnnotationSidecar.requireUnpairedLocal(path)
                }
                try beforeConditionalPublication?(path)
                status = item.withCString { from in
                    path.withCString { to in renamex_np(from, to, UInt32(RENAME_SWAP)) }
                }
                guard status == 0 else {
                    let code = errno
                    if code == ENOENT || code == ENOTDIR { throw WorkspaceError.changedExternally }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
                // The stage now belongs to the displaced writer. Never clean it
                // on an unverified result, including cancellation after exchange.
                ownsStage = false
                do {
                    if let identity = exportTarget?.identity,
                       LocalFileIdentity.read(item)?.refersToSameEntry(as: identity) != true {
                        throw WorkspaceError.changedExternally
                    }
                    if let originalMode {
                        guard try Self.verifyCurrentVersion(path: item, expected: version) == originalMode else {
                            throw WorkspaceError.changedExternally
                        }
                    } else {
                        // A relative symlink was moved one directory deeper.
                        // Verify its original referent without changing it.
                        let link = try FileManager.default.destinationOfSymbolicLink(atPath: item)
                        let referent = link.hasPrefix("/") ? link : (parent as NSString).appendingPathComponent(link)
                        _ = try Self.verifyCurrentVersion(path: referent, expected: version)
                    }
                    guard unlink(item) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    ownsStage = true
                } catch {
                    let recovery = retainDisplacedEntry(item: item, stage: stage, target: path)
                    throw DisplacedSaveError(recoveryPath: recovery)
                }
            } else {
                status = exclusiveRename(from: URL(fileURLWithPath: item), to: URL(fileURLWithPath: path))
            }
            guard status == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    /// Make the conflicting entry discoverable without touching the destination
    /// again. If the move fails, the private stage is itself the recovery location.
    private static func retainDisplacedEntry(item: String, stage: String, target: String) -> String {
        let parent = (target as NSString).deletingLastPathComponent
        let directory = (parent as NSString).appendingPathComponent("Bailey Save Recovery " + UUID().uuidString)
        let name = (target as NSString).lastPathComponent
        let renamedItem = (stage as NSString).appendingPathComponent(name)
        let storedName = exclusiveRename(from: URL(fileURLWithPath: item), to: URL(fileURLWithPath: renamedItem)) == 0
            ? name : "item"
        let destination = exclusiveRename(from: URL(fileURLWithPath: stage), to: URL(fileURLWithPath: directory)) == 0
            ? directory : stage
        return (LocalPathScope.physicalPath(destination) as NSString).appendingPathComponent(storedName)
    }

    /// Verify bytes through a bounded streaming, nonblocking regular-file FD,
    /// without trusting mtime or a pathname's original inode. An identical-byte
    /// replacement is accepted by policy; a symlink entry is replaced on commit.
    private static func verifyCurrentVersion(
        path: String, expected: WorkspaceFileVersion
    ) throws -> Int? {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { throw WorkspaceError.changedExternally }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, UInt64(info.st_size) == UInt64(expected.byteCount) else {
            throw WorkspaceError.changedExternally
        }
        let opened = info
        var digest = SHA256()
        try readBlocks(from: handle, count: expected.byteCount, earlyEOF: WorkspaceError.changedExternally) {
            digest.update(data: $0)
        }
        guard fstat(fd, &info) == 0, info.st_size >= 0,
              UInt64(info.st_size) == UInt64(expected.byteCount),
              info.st_dev == opened.st_dev, info.st_ino == opened.st_ino,
              info.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec,
              info.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
              info.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else {
            throw WorkspaceError.changedExternally
        }
        // A pathname may be replaced while the open FD is being hashed.
        // Verify that it still resolves to that FD, including through symlinks.
        var current = Darwin.stat()
        guard path.withCString({ fstatat(AT_FDCWD, $0, &current, 0) }) == 0,
              current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
            throw WorkspaceError.changedExternally
        }
        let checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard checksum == expected.sha256 else { throw WorkspaceError.changedExternally }
        guard lstat(path, &info) == 0 else { throw WorkspaceError.changedExternally }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return Int(info.st_mode & 0o7777)
        case S_IFLNK: return nil
        default: throw WorkspaceError.changedExternally
        }
    }

    /// Finder drop and local Files paste share the exact same transfer rules.
    @concurrent func transferLocalFiles(
        _ sources: [URL], into directory: String, move: Bool = false,
        authorizedRoot: String? = nil,
        expectedIdentities: [String: LocalFileIdentity]? = nil
    ) async -> LocalFileTransferResult {
        var result = LocalFileTransferResult()
        var seen = Set<URL>()
        let unique = sources.filter { seen.insert($0.standardizedFileURL).inserted }
        let selected = Set(ImageAnnotationSidecar.coalescedSelection(unique.filter(\.isFileURL).map { $0.standardizedFileURL.path }))
        let selectedDirectories = Set(unique.compactMap { source -> String? in
            guard source.isFileURL,
                  let identity = LocalFileIdentity.read(source.standardizedFileURL.path),
                  identity.mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else { return nil }
            return source.standardizedFileURL.path
        })
        for source in unique {
            guard source.isFileURL else {
                result.failures.append("Not a local file URL: \(source.absoluteString)")
                continue
            }
            let path = source.standardizedFileURL.path
            guard selected.contains(path) else { continue }
            var ancestor = (path as NSString).deletingLastPathComponent
            var includedByParent = false
            while ancestor != path {
                if selectedDirectories.contains(ancestor) {
                    includedByParent = true
                    break
                }
                let next = (ancestor as NSString).deletingLastPathComponent
                if next == ancestor { break }
                ancestor = next
            }
            if includedByParent { continue }
            if let expectedIdentities, expectedIdentities[path] == nil {
                result.failures.append("Source was missing when the transfer began: \(path)")
                continue
            }
            do {
                let outcome = try await Self.transferLocal(
                    from: source, into: URL(fileURLWithPath: directory), move: move,
                    expectedIdentity: expectedIdentities?[path], authorizedRoot: authorizedRoot
                )
                switch outcome {
                case .copied(let destination):
                    result.copied.append(destination)
                case .moved(let destination):
                    result.moved.append((path, destination))
                case .copiedPair(let destination):
                    result.copied.append(contentsOf: [destination, ImageAnnotationSidecar.path(for: destination)])
                case .movedPair(let destination):
                    result.moved.append((path, destination))
                    result.moved.append((ImageAnnotationSidecar.path(for: path), ImageAnnotationSidecar.path(for: destination)))
                case .copiedWithoutRemoval(let destination, let retainedAt):
                    result.copied.append(destination)
                    result.copiedWithoutRemoval.append((path, destination, retainedAt))
                    result.failures.append(
                        "Copied \(path) to \(destination), but the source remains at \(retainedAt)."
                    )
                case .unchanged: break
                }
            } catch {
                result.failures.append("\(source.path): \(error.localizedDescription)")
            }
        }
        return result
    }

    @concurrent func transferLocalFile(
        from source: String, into directory: String, move: Bool,
        expectedIdentity: LocalFileIdentity? = nil, authorizedRoot: String? = nil
    ) async throws -> LocalFileTransferOutcome {
        try await Self.transferLocal(
            from: URL(fileURLWithPath: source), into: URL(fileURLWithPath: directory),
            move: move, expectedIdentity: expectedIdentity, authorizedRoot: authorizedRoot
        )
    }

    @concurrent private static func transferLocal(
        from source: URL, into directory: URL, move: Bool,
        expectedIdentity: LocalFileIdentity?, authorizedRoot: String?
    ) async throws -> LocalFileTransferOutcome {
        guard source.isFileURL, source.host == nil || source.host == "localhost" else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let original = source.standardizedFileURL
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
        let physicalSource = parent.appendingPathComponent(original.lastPathComponent)
        guard let identity = LocalFileIdentity.read(physicalSource.path) else {
            throw WorkspaceError.notFound
        }
        guard expectedIdentity == nil || expectedIdentity == identity else {
            throw WorkspaceError.changedExternally
        }
        let type = identity.mode & UInt16(S_IFMT)
        guard type == UInt16(S_IFREG) || type == UInt16(S_IFDIR) || type == UInt16(S_IFLNK) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        }
        let target = directory.standardizedFileURL.resolvingSymlinksInPath()
        if let authorizedRoot {
            // The caller already pinned a physical root. Never resolve it again:
            // otherwise a replaced root symlink could redefine the authorization.
            let pinnedRoot = URL(fileURLWithPath: authorizedRoot).standardizedFileURL.path
            guard LocalPathScope.contains(target.path, in: pinnedRoot) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            }
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw WorkspaceError.notFound }
        if type == UInt16(S_IFDIR), LocalPathScope.contains(target.path, in: physicalSource.path) {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        if parent.path == target.path && move { return .unchanged }
        let pair = try await ImageAnnotationSidecar.pair(at: physicalSource.path, backend: shared)
        guard LocalFileIdentity.read(physicalSource.path) == identity,
              target.resolvingSymlinksInPath().path == target.path else { throw WorkspaceError.changedExternally }
        if parent.path == target.path {
            let name = original.lastPathComponent
            let ext = (name as NSString).pathExtension
            let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
            let extensionSuffix = ext.isEmpty ? "" : "." + ext
            let allowed = pathconf(target.path, _PC_NAME_MAX)
            let maxNameBytes = allowed > 0 ? Int(allowed) : 255
            for number in 1...Int.max {
                let suffix = number == 1 ? " copy" : " copy \(number)"
                let budget = maxNameBytes - suffix.utf8.count - extensionSuffix.utf8.count
                    - (pair == nil ? 0 : ImageAnnotationSidecar.suffix.utf8.count)
                guard budget > 0 else { throw CocoaError(.fileWriteInvalidFileName) }
                var truncatedStem = stem
                while truncatedStem.utf8.count > budget { truncatedStem.removeLast() }
                let candidate = target.appendingPathComponent(
                    truncatedStem + suffix + extensionSuffix
                )
                var existing = Darwin.stat()
                if lstat(candidate.path, &existing) == 0 { continue }
                if let pair {
                    if try await ImageAnnotationSidecar.entryExists(ImageAnnotationSidecar.path(for: candidate.path), backend: shared) { continue }
                    try await pair.copy(to: candidate.path, backend: shared)
                    return .copiedPair(candidate.path)
                }
                do {
                    try ImageAnnotationSidecar.requireUnpairedLocal(candidate.path)
                    try copyExclusive(from: physicalSource, to: candidate)
                    return .copied(candidate.path)
                } catch {
                    if lstat(candidate.path, &existing) == 0 { continue }
                    throw error
                }
            }
            throw CocoaError(.fileWriteFileExists)
        }
        let destination = target.appendingPathComponent(original.lastPathComponent)
        if let pair {
            if move {
                try await pair.move(to: destination.path, backend: shared)
                return .movedPair(destination.path)
            }
            try await pair.copy(to: destination.path, backend: shared)
            return .copiedPair(destination.path)
        }
        try ImageAnnotationSidecar.requireUnpairedLocal(destination.path)
        if move {
            return try moveExclusive(from: physicalSource, to: destination, identity: identity)
        }
        try copyExclusive(from: physicalSource, to: destination)
        return .copied(destination.path)
    }

    private struct FileSnapshotEntry: Equatable {
        let kind: UInt16
        let permissions: UInt16
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let checksum: String?
        let linkDestination: String?
        let attributes: [String: Data]
    }

    /// Read only real directory entries. Symlinks never expand into other trees.
    private static func fileSnapshot(_ root: URL) throws -> [String: FileSnapshotEntry] {
        var entries: [String: FileSnapshotEntry] = [:]
        func walk(_ relative: String) throws {
            try Task.checkCancellation()
            let path = relative.isEmpty ? root.path :
                (root.path as NSString).appendingPathComponent(relative)
            guard let entry = LocalFileIdentity.read(path) else { throw WorkspaceError.changedExternally }
            let kind = entry.mode & UInt16(S_IFMT)
            guard kind == UInt16(S_IFREG) || kind == UInt16(S_IFDIR) || kind == UInt16(S_IFLNK) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
            }
            var checksum: String?
            var link: String?
            if kind == UInt16(S_IFREG) {
                let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                defer { try? file.close() }
                var digest = SHA256()
                while let bytes = try file.read(upToCount: 1_048_576), !bytes.isEmpty {
                    try Task.checkCancellation()
                    digest.update(data: bytes)
                }
                checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
            } else if kind == UInt16(S_IFLNK) {
                link = try FileManager.default.destinationOfSymbolicLink(atPath: path)
            }
            entries[relative] = FileSnapshotEntry(
                kind: kind, permissions: entry.mode & 0o7777,
                size: kind == UInt16(S_IFREG) ? entry.size : 0,
                modifiedSeconds: entry.modifiedSeconds,
                modifiedNanoseconds: entry.modifiedNanoseconds,
                checksum: checksum, linkDestination: link,
                attributes: try extendedAttributes(of: path)
            )
            if kind == UInt16(S_IFDIR) {
                for child in try FileManager.default.contentsOfDirectory(atPath: path).sorted() {
                    try walk(relative.isEmpty ? child : relative + "/" + child)
                }
            }
        }
        try walk("")
        return entries
    }

    private static func extendedAttributes(of path: String) throws -> [String: Data] {
        let size = path.withCString { listxattr($0, nil, 0, XATTR_NOFOLLOW) }
        guard size >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard size > 0 else { return [:] }
        var buffer = [CChar](repeating: 0, count: Int(size))
        let read = buffer.withUnsafeMutableBufferPointer { pointer in
            path.withCString { listxattr($0, pointer.baseAddress, size_t(size), XATTR_NOFOLLOW) }
        }
        guard read == size else { throw WorkspaceError.changedExternally }
        let names = buffer.split(separator: 0).map {
            String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        var result: [String: Data] = [:]
        for name in names {
            let count = path.withCString { pathPointer in
                name.withCString { namePointer in
                    getxattr(pathPointer, namePointer, nil, 0, 0, XATTR_NOFOLLOW)
                }
            }
            guard count >= 0 else { throw WorkspaceError.changedExternally }
            var data = [UInt8](repeating: 0, count: Int(count))
            let actual = data.withUnsafeMutableBufferPointer { bytes in
                path.withCString { pathPointer in
                    name.withCString { namePointer in
                        getxattr(pathPointer, namePointer, bytes.baseAddress, count, 0, XATTR_NOFOLLOW)
                    }
                }
            }
            guard actual == count else { throw WorkspaceError.changedExternally }
            result[name] = Data(data)
        }
        return result
    }

    private static func exclusiveRename(from source: URL, to destination: URL) -> Int32 {
        source.path.withCString { from in
            destination.path.withCString { to in
                renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
    }

    private static func moveExclusive(
        from source: URL, to destination: URL, identity: LocalFileIdentity
    ) throws -> LocalFileTransferOutcome {
        guard LocalFileIdentity.read(source.path) == identity else {
            throw WorkspaceError.changedExternally
        }
        if exclusiveRename(from: source, to: destination) == 0 {
            guard let moved = LocalFileIdentity.read(destination.path),
                  moved.refersToSameEntry(as: identity) else {
                _ = exclusiveRename(from: destination, to: source)
                throw WorkspaceError.changedExternally
            }
            return .moved(destination.path)
        }
        let reason = errno
        guard reason == EXDEV else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(reason))
        }

        let sourceSnapshot = try fileSnapshot(source)
        try copyExclusive(from: source, to: destination)
        // A different disk cannot preserve the source inode; verify bytes, links and metadata.
        guard LocalFileIdentity.read(source.path) == identity,
              try fileSnapshot(source) == sourceSnapshot,
              try fileSnapshot(destination) == sourceSnapshot else {
            return .copiedWithoutRemoval(destination: destination.path, retainedAt: source.path)
        }

        // Move the original entry to a private name on its own volume before
        // removing it; a substituted path can never be mistaken for the copied source.
        let holding = source.deletingLastPathComponent()
            .appendingPathComponent(".bailey-move-" + UUID().uuidString)
        guard exclusiveRename(from: source, to: holding) == 0 else {
            return .copiedWithoutRemoval(destination: destination.path, retainedAt: source.path)
        }
        func retainedLocation() -> String {
            exclusiveRename(from: holding, to: source) == 0 ? source.path : holding.path
        }
        guard let held = LocalFileIdentity.read(holding.path),
              held.refersToSameEntry(as: identity),
              (try? fileSnapshot(holding)) == sourceSnapshot else {
            return .copiedWithoutRemoval(
                destination: destination.path, retainedAt: retainedLocation()
            )
        }
        let type = held.mode & UInt16(S_IFMT)
        if type == UInt16(S_IFDIR) {
            // Trash uses a directory move, not a potentially partial recursive delete.
            do {
                try FileManager.default.trashItem(at: holding, resultingItemURL: nil)
            } catch {
                return .copiedWithoutRemoval(
                    destination: destination.path, retainedAt: retainedLocation()
                )
            }
        } else if unlink(holding.path) != 0 {
            return .copiedWithoutRemoval(
                destination: destination.path, retainedAt: retainedLocation()
            )
        }
        return .moved(destination.path)
    }

    @concurrent func copy(from: String, to: String) async throws {
        try Self.copyExclusive(
            from: URL(fileURLWithPath: from).standardizedFileURL,
            to: URL(fileURLWithPath: to).standardizedFileURL
        )
    }

    private static func copyExclusive(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        var sourceInfo = Darwin.stat()
        guard lstat(source.path, &sourceInfo) == 0 else { throw WorkspaceError.notFound }
        let type = sourceInfo.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFDIR || type == S_IFLNK else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        }
        let parent = destination.deletingLastPathComponent()
        let parentReal = parent.resolvingSymlinksInPath().path
        if type == S_IFDIR,
           LocalPathScope.contains(parentReal, in: source.resolvingSymlinksInPath().path) {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        var occupied = Darwin.stat()
        if lstat(destination.path, &occupied) == 0 {
            throw CocoaError(.fileWriteFileExists)
        }
        // Verify bytes, links and supported metadata before publishing the staged entry.
        let originalContents = try fileSnapshot(source)
        let stagingDirectory = try fm.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: parent, create: true
        )
        defer { try? fm.removeItem(at: stagingDirectory) }
        let staged = stagingDirectory.appendingPathComponent(source.lastPathComponent)
        try fm.copyItem(at: source, to: staged)
        guard try fileSnapshot(staged) == originalContents,
              try fileSnapshot(source) == originalContents else {
            throw WorkspaceError.changedExternally
        }
        let status = exclusiveRename(from: staged, to: destination)
        guard status == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    @concurrent func createFile(path: String) async throws {
        try Data().write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }

    @concurrent func createDirectory(path: String) async throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: false
        )
    }

    @concurrent func rename(from: String, to: String) async throws {
        try FileManager.default.moveItem(atPath: from, toPath: to)
    }

    @concurrent func delete(paths: [String]) async throws {
        for path in paths {
            try FileManager.default.trashItem(
                at: URL(fileURLWithPath: path), resultingItemURL: nil
            )
        }
    }

    @concurrent func discardFingerprint(path: String) async throws -> WorkspaceDiscardFingerprint {
        try Self.discardFingerprintSync(path)
    }

    nonisolated static func discardFingerprintSync(_ path: String, allowingDirectory: Bool = true) throws
        -> WorkspaceDiscardFingerprint
    {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return .missing }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        guard allowingDirectory || (info.st_mode & mode_t(S_IFMT)) != mode_t(S_IFDIR) else {
            throw WorkspaceError.changedExternally
        }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath().path
        var directory = Darwin.stat()
        guard lstat(parent, &directory) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let modification = info.st_mtimespec
        let change = info.st_ctimespec
        return .entry("\(parent)\n\(directory.st_dev):\(directory.st_ino)\n"
            + "\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_size):"
            + "\(modification.tv_sec).\(modification.tv_nsec):\(change.tv_sec).\(change.tv_nsec)")
    }

    @concurrent func deleteReviewed(path: String, matching fingerprint: WorkspaceDiscardFingerprint) async throws {
        try Task.checkCancellation()
        guard fingerprint != .missing,
              try Self.discardFingerprintSync(path, allowingDirectory: false) == fingerprint else {
            throw WorkspaceError.changedExternally
        }
        // FileManager Trash has no conditional-inode primitive. Keep the
        // last check and move in the same backend call, without suspension.
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    /// The synchronous file metadata path used by local workspace operations.
    static func statSync(_ path: String) -> WorkspaceStat? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        // Following symlinks matches `FileManager.fileExists`, so a dangling
        // link reads as "does not exist" here as it did inline.
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
        // Preserve the link's editability type, but expose a regular target's
        // byte length so image previews can enforce their actual read budget.
        let attributes = try? fm.attributesOfItem(atPath: path)
        var linkedFileSize: Int?
        if isSymlink {
            var target = Darwin.stat()
            if path.withCString({ fstatat(AT_FDCWD, $0, &target, 0) }) == 0,
               (target.st_mode & S_IFMT) == S_IFREG {
                linkedFileSize = Int(target.st_size)
            }
        }
        return WorkspaceStat(
            isRegular: (attributes?[.type] as? FileAttributeType) == .typeRegular,
            isDirectory: isDirectory.boolValue,
            isSymlink: isSymlink,
            size: linkedFileSize ?? (attributes?[.size] as? Int) ?? 0,
            mtime: (attributes?[.modificationDate] as? Date) ?? .distantPast
        )
    }

    // MARK: - Commands

    static let loginShell: String = {
        if let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }()

    func run(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?
    ) async throws -> WorkspaceRunResult {
        // Waiting on pipe readers blocks, which an async function may not do,
        // so the whole launch runs on a background thread — where the panels
        // ran their `ps` and `lsof` calls before the seam existed.
        let command = Task.detached(priority: .utility) {
            try Self.runSync(argv: argv, cwd: cwd, env: env, stdin: stdin, timeout: timeout)
        }
        return try await withTaskCancellationHandler {
            try await command.value
        } onCancel: {
            command.cancel()
        }
    }

    func runLimited(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?, stdoutLimit: Int, stderrLimit: Int
    ) async throws -> WorkspaceRunResult {
        let command = Task.detached(priority: .utility) {
            try Self.runSync(argv: argv, cwd: cwd, env: env, stdin: stdin,
                             timeout: timeout, stdoutLimit: stdoutLimit, stderrLimit: stderrLimit)
        }
        return try await withTaskCancellationHandler {
            try await command.value
        } onCancel: {
            command.cancel()
        }
    }

    /// Shared synchronous pipe owner for workspace and Git commands.
    /// It is always called off the main actor and polls for task cancellation.
    static func runSync(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?, stdoutLimit: Int? = nil, stderrLimit: Int? = nil,
        preservePartialOnTimeout: Bool = false,
        honorTaskCancellation: Bool = true,
        resetTimeoutOnTransferProgress: Bool = false
    ) throws -> WorkspaceRunResult {
        if honorTaskCancellation { try Task.checkCancellation() }
        guard let executable = argv.first else { throw WorkspaceError.notFound }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(argv.dropFirst())
        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        }
        if let env { process.environment = env }

        let stdout = Pipe()
        let stderr = Pipe()
        let input = stdin.map { _ in Pipe() }
        process.standardOutput = stdout
        process.standardError = stderr
        if let input, fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        process.standardInput = input ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        defer {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGTERM)
                if exited.wait(timeout: .now() + .milliseconds(250)) == .timedOut,
                   process.isRunning {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + .milliseconds(250))
                }
            }
        }

        // One nonblocking owner drains both outputs and feeds stdin. A
        // separate input writer can outlive the process or block its caller.
        let outFD = stdout.fileHandleForReading.fileDescriptor
        let errFD = stderr.fileHandleForReading.fileDescriptor
        let inFD = input?.fileHandleForWriting.fileDescriptor
        defer {
            if let input { try? input.fileHandleForWriting.close() }
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }
        for fd in [outFD, errFD] + (inFD.map { [$0] } ?? []) {
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        let inputData = stdin ?? Data()
        var inputOffset = 0
        var inputOpen = inFD != nil
        var inputError: Error?
        func closeInput() {
            guard inputOpen else { return }
            inputOpen = false
            if let input { try? input.fileHandleForWriting.close() }
        }
        if inputData.isEmpty { closeInput() }

        var deadline = timeout.map { ProcessInfo.processInfo.systemUptime + $0 }
        var openFDs: Set<Int32> = [outFD, errFD]
        var outData = Data()
        var errData = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        func readAvailableOutput(_ fd: Int32) throws -> Bool {
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    if fd == outFD {
                        if let stdoutLimit, count > stdoutLimit - outData.count {
                            throw WorkspaceError.tooLarge
                        }
                        outData.append(buffer, count: count)
                        if resetTimeoutOnTransferProgress, let timeout {
                            deadline = ProcessInfo.processInfo.systemUptime + timeout
                        }
                    } else {
                        if let stderrLimit, count > stderrLimit - errData.count {
                            throw WorkspaceError.tooLarge
                        }
                        errData.append(buffer, count: count)
                    }
                    return true
                }
                if count == 0 {
                    openFDs.remove(fd)
                    return false
                }
                if errno == EINTR { continue }
                if errno == EAGAIN { return false }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        while !openFDs.isEmpty || process.isRunning {
            if honorTaskCancellation { try Task.checkCancellation() }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline,
               process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGTERM)
                if exited.wait(timeout: .now() + .milliseconds(250)) == .timedOut,
                   process.isRunning {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + .milliseconds(250))
                }
                if preservePartialOnTimeout {
                    return WorkspaceRunResult(status: -2, stdout: outData, stderr: errData)
                }
                throw WorkspaceError.timedOut
            }
            if inputOpen && !process.isRunning {
                inputError = NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
                closeInput()
            }
            var fds = openFDs.sorted().map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            if inputOpen, let inFD {
                fds.append(pollfd(fd: inFD, events: Int16(POLLOUT), revents: 0))
            }
            if fds.isEmpty {
                _ = exited.wait(timeout: .now() + .milliseconds(10))
                continue
            }
            let milliseconds = !process.isRunning ? 0 : (deadline.map {
                max(1, min(100, Int(($0 - ProcessInfo.processInfo.systemUptime) * 1_000)))
            } ?? 100)
            let ready = poll(&fds, nfds_t(fds.count), Int32(milliseconds))
            if ready < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            // A short-lived command can finish before poll reports its final
            // bytes. Drain each nonblocking pipe directly before returning;
            // never wait for an unrelated descendant to close an inherited FD.
            if ready == 0 && !process.isRunning {
                for fd in openFDs.sorted() {
                    while try readAvailableOutput(fd) {}
                }
                break
            }
            for entry in fds where entry.revents != 0 {
                if let inFD, entry.fd == inFD {
                    if entry.revents & Int16(POLLOUT) != 0 {
                        let written = inputData.withUnsafeBytes { bytes -> Int in
                            guard let base = bytes.baseAddress else { return 0 }
                            return Darwin.write(inFD, base.advanced(by: inputOffset),
                                                min(64 * 1024, bytes.count - inputOffset))
                        }
                        if written > 0 {
                            inputOffset += written
                            if resetTimeoutOnTransferProgress, let timeout {
                                deadline = ProcessInfo.processInfo.systemUptime + timeout
                            }
                            if inputOffset == inputData.count { closeInput() }
                        } else if written == 0 {
                            inputError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                            closeInput()
                        } else if errno != EAGAIN && errno != EINTR {
                            inputError = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                            closeInput()
                        }
                    } else if entry.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                        inputError = NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
                        closeInput()
                    }
                    continue
                }
                _ = try readAvailableOutput(entry.fd)
            }
        }
        if honorTaskCancellation { try Task.checkCancellation() }
        process.waitUntilExit()
        if inputOpen {
            inputError = NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
            closeInput()
        }
        if let inputError, process.terminationStatus == 0 { throw inputError }
        return WorkspaceRunResult(
            status: process.terminationStatus,
            stdout: outData,
            stderr: errData
        )
    }

}

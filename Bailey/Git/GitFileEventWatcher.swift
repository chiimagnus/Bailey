import CoreServices
import Foundation
import os

/// Native recursive change notifications for a local checkout and its Git metadata.
/// Files also needs paths and loss flags; Git keeps its existing change-only callback.
nonisolated final class GitFileEventWatcher {
    struct Event: Sendable {
        let path: String
        let flags: FSEventStreamEventFlags
    }

    private nonisolated final class Listener: Sendable {
        let notify: @Sendable ([Event]) -> Void

        init(_ notify: @escaping @Sendable ([Event]) -> Void) {
            self.notify = notify
        }
    }

    private let queue = DispatchQueue(label: "chiimagnus.bailey.git.file-events", qos: .utility)
    private let stream: FSEventStreamRef

    convenience init?(paths: [String], onChange: @escaping @Sendable () -> Void) {
        self.init(paths: paths, fileEvents: false, onEvents: { _ in onChange() })
    }

    convenience init?(paths: [String], onEvents: @escaping @Sendable ([Event]) -> Void) {
        self.init(paths: paths, fileEvents: true, onEvents: onEvents)
    }

    private init?(
        paths: [String], fileEvents: Bool, onEvents: @escaping @Sendable ([Event]) -> Void
    ) {
        guard !paths.isEmpty else { return nil }
        let listener = Listener(onEvents)
        // 回调可能在自己的队列上释放最后一个监听者；对象必须由 FSEvents 持有。
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(listener).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Listener>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Listener>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, rawFlags, _ in
            guard count > 0, let info else { return }
            let paths = Unmanaged<CFArray>.fromOpaque(rawPaths).takeUnretainedValue()
            var events: [Event] = []
            events.reserveCapacity(count)
            for index in 0..<min(count, CFArrayGetCount(paths)) {
                let path = unsafeBitCast(CFArrayGetValueAtIndex(paths, index), to: CFString.self)
                events.append(Event(path: path as String, flags: rawFlags[index]))
            }
            if !events.isEmpty {
                let listener = Unmanaged<Listener>.fromOpaque(info).takeUnretainedValue()
                listener.notify(events)
            }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer |
            (fileEvents ? kFSEventStreamCreateFlagFileEvents : 0)
        )
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Observe content inputs independently of the Files and Git panels.
    @MainActor
    static func watchContent(
        files: [String], gitDirectories: [String] = [],
        onChange: @MainActor () -> Void
    ) async {
        let metadata = gitDirectories.map(LocalPathScope.physicalPath)
        func targets() -> Set<String> {
            Set(files.flatMap { path in
                [LocalPathScope.resolvedPath(path),
                 LocalPathScope.physicalPath((path as NSString).deletingLastPathComponent)
                    + "/" + (path as NSString).lastPathComponent]
            })
        }
        var watched = targets()
        while !Task.isCancelled {
            let parents = watched.map { path -> String in
                var parent = (path as NSString).deletingLastPathComponent
                while !parent.isEmpty && parent != "/" && !FileManager.default.fileExists(atPath: parent) {
                    parent = (parent as NSString).deletingLastPathComponent
                }
                return parent
            }
            let inputs = parents + metadata
            guard let first = inputs.first else { return }
            let paths = Self.paths(root: first, gitDirectory: nil, worktrees: Array(inputs.dropFirst()))
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let renew = OSAllocatedUnfairLock(initialState: false)
            let files = watched
            guard let watcher = Self(paths: paths, onEvents: { batch in
                let rootChanged = batch.contains { $0.flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 }
                if rootChanged { renew.withLock { $0 = true } }
                if rootChanged || batch.contains(where: { affectsContent($0, files: files, metadata: metadata) }) {
                    continuation.yield(())
                }
            }) else { return }
            defer { continuation.finish(); withExtendedLifetime(watcher) {} }
            guard !Task.isCancelled else { return }
            // SinceNow cannot replay an external write between the snapshot and subscription.
            onChange()
            for await _ in events {
                guard !Task.isCancelled else { return }
                let next = targets()
                if renew.withLock({ $0 }) || next != watched {
                    watched = next
                    break
                }
                onChange()
            }
        }
    }

    static func affectsContent(_ event: Event, files: Set<String>, metadata: [String]) -> Bool {
        let lost = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
        if event.flags & UInt32(lost) != 0 { return true }
        if files.contains(event.path) { return true }
        let topology = kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemCreated
        if event.flags & UInt32(topology) != 0,
           files.contains(where: { LocalPathScope.contains($0, in: event.path) }) { return true }
        return metadata.contains { directory in
            let prefix = directory + "/"
            guard event.path.hasPrefix(prefix) else { return false }
            let path = event.path.dropFirst(prefix.count)
            return path == "index" || path == "HEAD" || path == "packed-refs"
                || path == "refs/heads" || path.hasPrefix("refs/heads/")
                || path == "reftable" || path.hasPrefix("reftable/")
        }
    }

    static func paths(
        root: String, gitDirectory: String?, worktrees: [String] = []
    ) -> [String] {
        var candidates = [root] + worktrees
        if let gitDirectory { candidates += gitMetadataDirectories(gitDirectory) }
        let filesystem = FileManager.default
        var paths: [String] = []
        for path in candidates.map(LocalPathScope.physicalPath)
            .sorted(by: { $0.count < $1.count }) {
            var isDirectory: ObjCBool = false
            guard filesystem.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  !paths.contains(where: { LocalPathScope.contains(path, in: $0) })
            else { continue }
            paths.append(path)
        }
        return paths
    }

    static func gitMetadataDirectories(_ gitDirectory: String) -> [String] {
        let physicalDirectory = LocalPathScope.physicalPath(gitDirectory)
        var paths = [physicalDirectory]
        let commonDirFile = URL(fileURLWithPath: physicalDirectory, isDirectory: true)
            .appendingPathComponent("commondir")
        if let relative = try? String(contentsOf: commonDirFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !relative.isEmpty {
            let common = relative.hasPrefix("/") ? relative : physicalDirectory + "/" + relative
            paths.append(LocalPathScope.physicalPath(common))
        }
        return paths
    }
}

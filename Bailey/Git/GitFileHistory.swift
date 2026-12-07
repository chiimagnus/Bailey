import Foundation

/// One file's identity at the time File History was opened, not a live HEAD alias.
nonisolated enum GitFileHistory {
    struct Target: Sendable {
        let root: String
        let head: String
        let path: String
    }

    struct Entry: Identifiable, Sendable {
        let id: String
        let parent: String?
        let date: Date
        let author: String
        let subject: String
        let status: Character
        let path: String
        let originalPath: String?
    }

    struct Page: Sendable {
        let entries: [Entry]
        let hasMore: Bool
    }

    struct ReadError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func malformed() -> ReadError {
        .init(String(localized: "Unable to read file history.", table: "Git"))
    }

    private static func read(
        _ args: [String], in directory: String, backend: WorkspaceBackend,
        limit: Int = 8 * 1024 * 1024
    ) async throws -> Data {
        let result = await GitCommandExecution.runData(
            args, in: directory, timeout: 20, stdoutLimit: limit, backend: backend
        )
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw result.stderr.isEmpty ? malformed() : ReadError(result.stderr)
        }
        return result.stdout
    }

    @concurrent static func target(for absolutePath: String, backend: WorkspaceBackend) async throws -> Target? {
        let directory = (absolutePath as NSString).deletingLastPathComponent
        let name = (absolutePath as NSString).lastPathComponent
        // Run from the file's own directory, as source diffs do, so aliases
        // and nested repositories do not inherit the Git panel's current root.
        let top = await GitCommandExecution.run(
            ["rev-parse", "--show-toplevel"], in: directory, timeout: 15, backend: backend
        )
        try Task.checkCancellation()
        if top.status == 128 && top.stderr.contains("not a git repository") { return nil }
        guard top.status == 0, top.stdout.hasSuffix("\n") else {
            throw top.stderr.isEmpty ? malformed() : ReadError(top.stderr)
        }
        let root = String(top.stdout.dropLast())
        let index = try await read(
            ["--literal-pathspecs", "ls-files", "--full-name", "-z", "--", name],
            in: directory, backend: backend, limit: 256 * 1024
        )
        guard !index.isEmpty else { return nil }
        guard index.last == 0,
              let first = index.split(separator: 0).first,
              let path = String(data: Data(first), encoding: .utf8) else { throw malformed() }
        let headResult = await GitCommandExecution.run(
            ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
            in: root, timeout: 15, backend: backend
        )
        try Task.checkCancellation()
        if headResult.status == 1 && headResult.stderr.isEmpty { return nil }
        let head = headResult.stdout.trimmingCharacters(in: .newlines)
        guard headResult.status == 0, isOID(head) else {
            throw headResult.stderr.isEmpty ? malformed() : ReadError(headResult.stderr)
        }
        let tree = try await read(["--literal-pathspecs", "ls-tree", "-z", head, "--", path],
                                  in: root, backend: backend, limit: 256 * 1024)
        if let tab = tree.firstIndex(of: 9), String(decoding: tree[..<tab], as: UTF8.self).contains(" blob ") {
            return Target(root: root, head: head, path: path)
        }
        // A newly staged file has no history unless Git detects an actual index rename.
        let staged = try await read(
            ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--find-renames",
             "--name-status", "-z", "--diff-filter=R", head, "--"], in: root, backend: backend
        )
        guard let changes = GitStatusModel.parseGitFileChanges(staged) else { throw malformed() }
        guard let old = changes.first(where: { equalPath($0.path, path) })?.originalPath else { return nil }
        return Target(root: root, head: head, path: old)
    }

    @concurrent static func page(for target: Target, limit: Int, backend: WorkspaceBackend) async throws -> Page {
        let data = try await read([
            "--literal-pathspecs", "log", "--first-parent", "--diff-merges=first-parent",
            "--follow", "--find-renames", "--no-ext-diff", "--no-textconv", "--no-notes",
            "--no-show-signature", "--encoding=UTF-8", "--max-count=\(limit + 1)", "--name-status", "-z",
            "--format=%x00%x00%H%x00%P%x00%at%x00%an%x00%s%x00", target.head, "--", target.path
        ], in: target.root, backend: backend)
        if data.isEmpty { return Page(entries: [], hasMore: false) }
        guard let text = String(data: data, encoding: .utf8) else { throw malformed() }
        let parts = text.components(separatedBy: "\0")
        var i = 0
        var visited = 0
        var path = target.path
        var entries: [Entry] = []
        while i < parts.count - 1 {
            guard i + 7 < parts.count, parts[i].isEmpty, parts[i + 1].isEmpty,
                  isOID(parts[i + 2]), let timestamp = Double(parts[i + 4]),
                  timestamp.isFinite, parts[i + 7].isEmpty else { throw malformed() }
            if visited >= limit { return Page(entries: entries, hasMore: true) }
            visited += 1
            let oid = parts[i + 2]
            let parent = parts[i + 3].split(separator: " ").first.map(String.init)
            if let parent, !isOID(parent) { throw malformed() }
            let author = parts[i + 5], subject = parts[i + 6]
            i += 8
            let start = i
            while i < parts.count && !parts[i].isEmpty { i += 1 }
            guard start < i else { continue }
            var record = parts[start..<i].joined(separator: "\0")
            if record.hasPrefix("\n") { record.removeFirst() }
            guard let files = GitStatusModel.parseGitFileChanges(Data((record + "\0").utf8)) else {
                throw malformed()
            }
            guard let file = files.first(where: { equalPath($0.path, path) }), file.status != "D" else {
                continue
            }
            entries.append(Entry(
                id: oid, parent: parent, date: Date(timeIntervalSince1970: timestamp),
                author: author, subject: subject, status: file.status,
                path: file.path, originalPath: file.originalPath
            ))
            if file.status == "A" || file.status == "C" {
                // Git's path search can keep going into an unrelated earlier occupant.
                return Page(entries: entries, hasMore: false)
            }
            if let old = file.originalPath { path = old }
        }
        return Page(entries: entries, hasMore: false)
    }

    private static func equalPath(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    private static func isOID(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64)
            && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

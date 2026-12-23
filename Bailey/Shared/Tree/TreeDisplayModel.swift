import Foundation

nonisolated enum TreeDisplayModel {
    enum Status: Equatable, Sendable {
        case modified, added, untracked, deleted, renamed, copied, conflict, ignored, changed

        init(_ character: Character) {
            switch character {
            case "M": self = .modified
            case "A": self = .added
            case "?": self = .untracked
            case "D": self = .deleted
            case "R": self = .renamed
            case "C": self = .copied
            case "U": self = .conflict
            case "!": self = .ignored
            default: self = .changed
            }
        }

        init(staged: Character, unstaged: Character, isConflict: Bool) {
            let statuses = [staged, unstaged]
            if isConflict || statuses.contains("U") { self = .conflict }
            else if statuses.contains("?") { self = .untracked }
            else if staged == "A" { self = .added }
            else if statuses.contains("D") { self = .deleted }
            else if statuses.contains("R") { self = .renamed }
            else if statuses.contains("C") { self = .copied }
            else if staged == "." && unstaged == "." { self = .modified }
            else { self.init(unstaged == "." ? staged : unstaged) }
        }

        var accessibilityName: String {
            switch self {
            case .modified: String(localized: "Modified", table: "Sidebar")
            case .added: String(localized: "Added", table: "Sidebar")
            case .untracked: String(localized: "Untracked", table: "Sidebar")
            case .deleted: String(localized: "Deleted", table: "Sidebar")
            case .renamed: String(localized: "Renamed", table: "Sidebar")
            case .copied: String(localized: "Copied", table: "Sidebar")
            case .conflict: String(localized: "Conflict", table: "Sidebar")
            case .ignored: String(localized: "Ignored", table: "Sidebar")
            case .changed: String(localized: "Changed", table: "Sidebar")
            }
        }

        var directoryPriority: Int {
            switch self {
            case .conflict: 8
            case .deleted: 7
            case .modified, .changed: 6
            case .added: 5
            case .untracked: 4
            case .renamed: 3
            case .copied: 2
            case .ignored: 1
            }
        }
    }

    struct Row: Identifiable, Equatable, Sendable {
        struct CompactComponent: Identifiable, Equatable, Sendable {
            let name: String
            let path: String
            var isSymlink = false
            var id: String { path }

            var accessibilityLabel: String {
                guard isSymlink else { return name }
                return name + ", " + String(localized: "Symbolic Link", table: "Sidebar")
            }
        }

        var id: String { namespace + path + (isDirectory ? "/" : "") }
        let name: String
        let path: String
        let isDirectory: Bool
        var isSymlink = false
        var depth = 0
        var compactPrefix: [CompactComponent] = []
        var isDraft = false
        var isExpanded = false
        var status: Status?
        var namespace = ""

        var component: CompactComponent { .init(name: name, path: path, isSymlink: isSymlink) }
        var compactComponents: [CompactComponent] { compactPrefix + [component] }

        var displayName: String {
            compactPrefix.isEmpty ? name : compactComponents.map(\.name).joined(separator: " / ")
        }

        func item(for component: CompactComponent) -> Row {
            Row(name: component.name, path: component.path, isDirectory: true,
                isSymlink: component.isSymlink, depth: depth)
        }

        var accessibilityLabel: String {
            let title = compactPrefix.isEmpty ? component.accessibilityLabel :
                compactComponents.map(\.accessibilityLabel).joined(separator: " / ")
            return status.map { title + ", " + $0.accessibilityName } ?? title
        }
    }

    // The source supplies one directory at a time, synchronously for Git or
    // asynchronously for disk/SSH. Only this traversal owns display semantics.
    struct Traversal {
        private enum Step {
            case root(String)
            case row(Row, compactDepth: Int)
        }

        private struct Siblings {
            var unvisited: ArraySlice<Row>
            let depth: Int
        }

        private var next: Step?
        private var siblings: [Siblings] = []
        private var reading: Step?
        private let expanded: (String) -> Bool
        private let inspectDirectory: (String) -> Bool
        private let foldDirectory: (String) -> Bool
        private let directoryDepthLimit: Int?
        private(set) var rows: [Row] = []
        private(set) var rootReadable = true

        /// Only directories whose entries are already known or explicitly
        /// expanded may enter the next read batch.
        var pendingDirectories: [String] {
            var directories: [String] = []
            func append(_ row: Row) {
                if row.isDirectory, !row.isDraft, inspectDirectory(row.path) { directories.append(row.path) }
            }
            // Preserve the old pending-stack order used for batched reads.
            for frame in siblings {
                for row in frame.unvisited.reversed() { append(row) }
            }
            if case .row(let row, _) = next { append(row) }
            return directories
        }

        init(
            root: String, directoryDepthLimit: Int? = nil,
            inspectDirectory: @escaping (String) -> Bool = { _ in true },
            foldDirectory: @escaping (String) -> Bool = { _ in true },
            expanded: @escaping (String) -> Bool
        ) {
            next = .root(root)
            self.directoryDepthLimit = directoryDepthLimit
            self.inspectDirectory = inspectDirectory
            self.foldDirectory = foldDirectory
            self.expanded = expanded
        }

        private mutating func takeNext() -> Step? {
            if let step = next {
                next = nil
                return step
            }
            guard let group = siblings.indices.last,
                  var row = siblings[group].unvisited.popFirst() else { return nil }
            row.depth = siblings[group].depth
            if siblings[group].unvisited.isEmpty { siblings.removeLast() }
            return .row(row, compactDepth: 0)
        }

        mutating func nextDirectory() -> String? {
            while let step = takeNext() {
                switch step {
                case .root(let path):
                    reading = step
                    return path
                case .row(var row, _):
                    if row.isDirectory && !row.isDraft && inspectDirectory(row.path) {
                        reading = step
                        return row.path
                    }
                    row.isExpanded = row.isDirectory && expanded(row.path)
                    rows.append(row)
                }
            }
            return nil
        }

        /// Receives the source's pre-sorted children.
        mutating func receive(_ children: [Row]?) {
            guard let reading else { return }
            self.reading = nil
            switch reading {
            case .root:
                rootReadable = children != nil
                if let children {
                    // A normalized flat listing is already its complete projection.
                    if children.allSatisfy({ !$0.isDirectory && $0.depth == 0 && !$0.isExpanded }) {
                        rows = children
                    } else {
                        rows.reserveCapacity(children.count)
                        enqueue(children, depth: 0)
                    }
                }
            case .row(var row, let compactDepth):
                if (directoryDepthLimit.map({ compactDepth < $0 }) ?? true),
                   foldDirectory(row.path),
                   let children, children.count == 1, var child = children.first,
                   child.isDirectory, !child.isDraft, inspectDirectory(child.path) {
                    child.depth = row.depth
                    child.compactPrefix = row.compactComponents
                    next = .row(child, compactDepth: compactDepth + 1)
                } else {
                    row.isExpanded = expanded(row.path)
                    rows.append(row)
                    if row.isExpanded, directoryDepthLimit.map({ row.depth < $0 - 1 }) ?? true {
                        enqueue(children ?? [], depth: row.depth + 1)
                    }
                }
            }
        }

        private mutating func enqueue(_ children: [Row], depth: Int) {
            if !children.isEmpty { siblings.append(Siblings(unvisited: children[...], depth: depth)) }
        }
    }

    static func compareChildren(_ first: Row, _ second: Row) -> ComparisonResult {
        if first.isDraft != second.isDraft { return first.isDraft ? .orderedAscending : .orderedDescending }
        if first.isDirectory != second.isDirectory {
            return first.isDirectory ? .orderedAscending : .orderedDescending
        }
        return first.name.localizedStandardCompare(second.name)
    }

    static func sortChildren(_ rows: inout [Row]) {
        rows.sort { compareChildren($0, $1) == .orderedAscending }
    }

    // The hierarchy and sibling order depend on the source, not disclosure.
    struct PathTree: Sendable {
        private let prefix: String
        private let expandedRows: [Row]
        private let subtreeEnds: [Int]

        init(_ files: [Row], section: String) {
            prefix = section + ":"
            var directories: [String: [String: Row]] = [:]
            var seen: Set<String> = []
            for file in files {
                guard seen.insert(file.path + (file.isDirectory ? "/" : "")).inserted else { continue }
                let components = file.path.split(separator: "/")
                var parent = ""
                for (index, name) in components.enumerated() {
                    let path = parent.isEmpty ? String(name) : parent + "/" + name
                    let key = path + (index == components.count - 1 && !file.isDirectory ? "" : "/")
                    var row = index == components.count - 1
                        ? file : (directories[parent]?[key] ?? Row(name: String(name), path: path, isDirectory: true))
                    row.namespace = section + ":"
                    if row.isDirectory, let status = file.status,
                       status.directoryPriority > (row.status?.directoryPriority ?? 0) {
                        row.status = status
                    }
                    directories[parent, default: [:]][key] = row
                    parent = path
                }
            }
            let sorted = directories.mapValues {
                var entries = Array($0.values)
                sortChildren(&entries)
                return entries
            }
            // Compaction, sibling order and depth are properties of the
            // immutable source. Compute them once with the shared traversal.
            var traversal = Traversal(root: "") { _ in true }
            while let directory = traversal.nextDirectory() {
                traversal.receive(sorted[directory] ?? [])
            }
            let rows = traversal.rows
            expandedRows = rows
            var ends = [Int](repeating: rows.count, count: rows.count)
            var ancestors: [Int] = []
            for index in rows.indices {
                while let parent = ancestors.last, rows[parent].depth >= rows[index].depth {
                    ends[parent] = index
                    ancestors.removeLast()
                }
                if rows[index].isDirectory { ancestors.append(index) }
            }
            subtreeEnds = ends
        }

        func rows(collapsed: Set<String>, disclosurePrefix: String? = nil) -> [Row] {
            guard !collapsed.isEmpty else { return expandedRows }
            let prefix = disclosurePrefix ?? self.prefix
            // Disclosure walks only visible rows and jumps over a folded
            // subtree; no rebuilding or visiting its hidden descendants.
            var result: [Row] = []
            var index = 0
            while index < expandedRows.count {
                var row = expandedRows[index]
                if row.isDirectory, let folded = row.compactPrefix.firstIndex(where: {
                    collapsed.contains(prefix + $0.path)
                }) {
                    // A different section or filter may compact a folded ancestor.
                    // Keep that ancestor actionable, without walking its hidden children.
                    let folder = row.compactPrefix[folded]
                    row = Row(name: folder.name, path: folder.path, isDirectory: true,
                              isSymlink: folder.isSymlink, depth: row.depth,
                              compactPrefix: Array(row.compactPrefix[..<folded]),
                              status: row.status, namespace: row.namespace)
                    index = subtreeEnds[index]
                } else if row.isDirectory, collapsed.contains(prefix + row.path) {
                    row.isExpanded = false
                    index = subtreeEnds[index]
                } else {
                    index += 1
                }
                result.append(row)
            }
            return result
        }
    }

}

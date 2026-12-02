import Foundation

/// Commit rails follow known parent IDs to their loaded node or the page boundary.
/// Stash and worktree links still require their visible base/HEAD.
nonisolated struct CommitGraphLayout: Sendable {
    /// An uncommitted checkout with no visible HEAD has no known branch color.
    static let unconnectedWorktreeColor = -1

    struct Node: Equatable, Sendable {
        let lane: Int
        let color: Int
    }

    struct Rail: Hashable, Sendable {
        let lane: Int
        let color: Int
    }

    enum Link: Hashable, Sendable {
        case incoming(Rail)
        case outgoing(Rail)
        case through(Rail)
        case depart(from: Int, to: Int, color: Int)
        case arrive(from: Int, to: Int, color: Int)
    }

    struct Row {
        let node: Node
        var links: [Link] = []
        var bottomRails: [Rail] = []
    }

    /// Edge endpoints are stored once per commit. Passing rails are stored
    /// against ranges, not materialized as a copy for every intervening row.
    nonisolated final class Rows: RandomAccessCollection, Sendable {
        fileprivate struct RankedLink: Sendable {
            let ordinal: Int
            let link: Link
        }

        fileprivate struct Entry: Sendable {
            let node: Node
            var endpoints: [RankedLink] = []
        }

        private let entries: [Entry]
        private let transit: [Int: [RankedLink]]

        fileprivate init(entries: [Entry], transit: [Int: [RankedLink]]) {
            self.entries = entries
            self.transit = transit
        }

        var startIndex: Int { 0 }
        var endIndex: Int { entries.count }

        func node(at index: Int) -> Node { entries[index].node }

        fileprivate static func indexTransit(
            _ rail: Rail, ordinal: Int, range: Range<Int>, rowCount: Int,
            into transit: inout [Int: [RankedLink]]
        ) {
            // The usual iterative interval index: add each cover node once,
            // then point lookup only visits that row's ancestors.
            let link = RankedLink(ordinal: ordinal, link: .through(rail))
            var lower = range.lowerBound + rowCount
            var upper = range.upperBound + rowCount
            while lower < upper {
                if !lower.isMultiple(of: 2) {
                    transit[lower, default: []].append(link)
                    lower += 1
                }
                if !upper.isMultiple(of: 2) {
                    upper -= 1
                    transit[upper, default: []].append(link)
                }
                lower /= 2
                upper /= 2
            }
        }

        subscript(index: Int) -> Row {
            let entry = entries[index]
            var ordered = entry.endpoints
            if !transit.isEmpty {
                var key = entries.count + index
                while key > 0 {
                    if let span = transit[key] { ordered.append(contentsOf: span) }
                    key /= 2
                }
                // Distinct edge roles keep their original visitation order.
                if ordered.count != entry.endpoints.count {
                    ordered.sort { $0.ordinal < $1.ordinal }
                }
            }
            var seen = Set<Link>(minimumCapacity: ordered.count)
            var rails = Set<Rail>(minimumCapacity: ordered.count)
            var row = Row(node: entry.node)
            row.links.reserveCapacity(ordered.count)
            for ranked in ordered where seen.insert(ranked.link).inserted {
                row.links.append(ranked.link)
                switch ranked.link {
                case .outgoing(let rail), .through(let rail):
                    rails.insert(rail)
                case .depart(_, let to, let color):
                    rails.insert(Rail(lane: to, color: color))
                case .incoming, .arrive:
                    break
                }
            }
            row.bottomRails = rails.sorted {
                $0.lane == $1.lane ? $0.color < $1.color : $0.lane < $1.lane
            }
            return row
        }
    }

    let rows: Rows
    let laneCount: Int
    private(set) var knownHeadHistory: Set<String>

    private static func realPositions(in commits: [GitStatusModel.RecentCommit]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: commits.enumerated().compactMap {
            $0.element.stash == nil && $0.element.worktree == nil
                ? ($0.element.hash, $0.offset) : nil
        })
    }

    private static func headHistory(
        in commits: [GitStatusModel.RecentCommit], positions: [String: Int]
    ) -> Set<String> {
        guard let headIndex = commits.firstIndex(where: {
            $0.stash == nil && $0.worktree == nil && $0.references.contains {
                $0.kind == .currentBranch || $0.kind == .detachedHead
            }
        }) else { return [] }
        var history: Set<String> = []
        var pending = [headIndex]
        while let index = pending.popLast() {
            let commit = commits[index]
            guard history.insert(commit.hash).inserted else { continue }
            pending += commit.parentHashes.compactMap { hash in
                guard let parentIndex = positions[hash], parentIndex > index else { return nil }
                return parentIndex
            }
        }
        return history
    }

    // A checkout, ref label or worktree annotation is not a graph edge.
    // Reuse geometry only when the ordered row identities, roles and parents match.
    func reusingGeometry(
        from previous: [GitStatusModel.RecentCommit],
        for commits: [GitStatusModel.RecentCommit]
    ) -> Self? {
        guard previous.count == commits.count,
              zip(previous, commits).allSatisfy({ old, new in
                  old.hash == new.hash && old.parentHashes == new.parentHashes
                      && (old.stash != nil) == (new.stash != nil)
                      && (old.worktree != nil) == (new.worktree != nil)
              }) else { return nil }
        var updated = self
        updated.knownHeadHistory = Self.headHistory(in: commits, positions: Self.realPositions(in: commits))
        return updated
    }

    init(commits: [GitStatusModel.RecentCommit]) {
        let positions = Self.realPositions(in: commits)
        knownHeadHistory = Self.headHistory(in: commits, positions: positions)
        var nodes = [Node?](repeating: nil, count: commits.count)

        var reservations: [(lane: Int, color: Int, first: Int, last: Int)] = []
        let paletteSize = 12
        var activeLanes = IndexSet()
        var activeColorCounts = [Int](repeating: 0, count: paletteSize)
        var endRows = IndexSet()
        var ending: [Int: [Int]] = [:]
        // Allocate paths in history order, independent of the active checkout.
        // Stashes retain separate display lanes; worktree rows are attached after the graph.
        let historyRows = commits.indices.filter { commits[$0].worktree == nil }
        let order = historyRows.filter { commits[$0].stash == nil }
            + historyRows.filter { commits[$0].stash != nil }
        for start in order where nodes[start] == nil {
            var path: [Int] = []
            var cursor = start
            var end = start
            while nodes[cursor] == nil {
                path.append(cursor)
                guard let parent = commits[cursor].parentHashes.first else { break }
                guard let next = positions[parent], next > cursor else {
                    // Only real commits can continue beyond the loaded page.
                    if commits[cursor].stash == nil {
                        end = commits.count
                    }
                    break
                }
                end = next
                if commits[cursor].stash != nil || nodes[next] != nil { break }
                cursor = next
            }
            let lane: Int
            let color: Int
            let nextColor = reservations.count % paletteSize
            if commits[start].stash == nil {
                // Real paths arrive in ascending row order. The only
                // previous intervals that can overlap are still active.
                while let last = endRows.first, last < start {
                    endRows.remove(last)
                    for old in ending.removeValue(forKey: last) ?? [] {
                        let expired = reservations[old]
                        activeLanes.remove(expired.lane)
                        activeColorCounts[expired.color] -= 1
                    }
                }
                lane = activeLanes.rangeView.first.flatMap {
                    $0.lowerBound == 0 ? $0.upperBound : nil
                } ?? 0
                color = activeColorCounts.firstIndex(of: 0) ?? nextColor
                activeLanes.insert(lane)
                activeColorCounts[color] += 1
                endRows.insert(end)
                ending[end, default: []].append(reservations.count)
            } else {
                // Stashes are laid out after the Git DAG, not in its sweep
                // order. A stash can overlap both earlier and later paths.
                let concurrent = reservations.filter { $0.first <= end && start <= $0.last }
                let occupiedLanes = Set(concurrent.map(\.lane))
                var firstFree = 0
                while occupiedLanes.contains(firstFree) { firstFree += 1 }
                lane = firstFree
                let occupiedColors = Set(concurrent.map(\.color))
                color = (0..<paletteSize).first { !occupiedColors.contains($0) } ?? nextColor
            }
            for index in path { nodes[index] = Node(lane: lane, color: color) }
            reservations.append((lane, color, start, end))
        }

        var endpoints = [[Rows.RankedLink]](repeating: [], count: commits.count)
        var transit: [Int: [Rows.RankedLink]] = [:]
        var occupied: [Int: IndexSet] = [:]
        var largestLane = -1
        for (index, node) in nodes.enumerated() {
            guard let node else { continue }
            largestLane = max(largestLane, node.lane)
            occupied[node.lane, default: IndexSet()].insert(index)
        }
        func clear(_ lane: Int, across range: Range<Int>) -> Bool {
            occupied[lane]?.intersects(integersIn: range) != true
        }
        func firstClearLane(across range: Range<Int>) -> Int {
            var lane = 0
            while !clear(lane, across: range) { lane += 1 }
            return lane
        }

        var ordinal = 0
        func connect(_ index: Int, to parentIndex: Int, via lane: Int, color: Int) {
            let from = nodes[index]!
            let rail = Rail(lane: lane, color: color)
            let outgoing: Link = from.lane == lane
                ? .outgoing(rail) : .depart(from: from.lane, to: lane, color: color)
            endpoints[index].append(.init(ordinal: ordinal, link: outgoing))
            if parentIndex < nodes.count, let to = nodes[parentIndex] {
                let incoming: Link = to.lane == lane
                    ? .incoming(rail) : .arrive(from: lane, to: to.lane, color: color)
                endpoints[parentIndex].append(.init(ordinal: ordinal, link: incoming))
            }
            Rows.indexTransit(rail, ordinal: ordinal, range: (index + 1)..<parentIndex,
                              rowCount: nodes.count, into: &transit)
            ordinal += 1
        }

        // Occupancy is stored once in display coordinates. Routing may only
        // see the interval bounded by history rows; inserting state in an
        // otherwise empty gap must not change a real edge's departure.
        var previousHistoryRow = [Int](repeating: -1, count: commits.count + 1)
        for (previous, row) in zip(historyRows, historyRows.dropFirst()) {
            previousHistoryRow[row] = previous
        }
        previousHistoryRow[commits.count] = historyRows.last ?? -1
        for (row, index) in historyRows.enumerated() {
            let commit = commits[index]
            let from = nodes[index]!
            let first = row + 1 < historyRows.count ? historyRows[row + 1] : commits.count
            for (parentOffset, hash) in commit.parentHashes.enumerated() {
                let parentIndex = positions[hash] ?? commits.count
                guard parentIndex > index, parentIndex < commits.count || commit.stash == nil else { continue }
                let to = parentIndex < commits.count ? nodes[parentIndex] : nil
                let color = parentOffset == 0 ? from.color : to?.color ?? from.color
                let between = first..<max(first, previousHistoryRow[parentIndex] + 1)
                var lane = parentOffset == 0 ? from.lane : to?.lane ?? from.lane
                if !clear(lane, across: between) {
                    let alternate = parentOffset == 0 ? to?.lane ?? from.lane : from.lane
                    lane = clear(alternate, across: between) ? alternate : firstClearLane(across: between)
                }
                largestLane = max(largestLane, lane)
                occupied[lane, default: IndexSet()].insert(integersIn: index..<min(parentIndex + 1, commits.count))
                connect(index, to: parentIndex, via: lane, color: color)
            }
        }

        // Worktree state is not part of the DAG: place it after the real rails.
        // The projection groups dirty checkouts immediately before their HEAD;
        // the same group can share its route, and different groups never cross.
        for index in commits.indices where commits[index].worktree != nil {
            if let hash = commits[index].parentHashes.first, let head = positions[hash], head > index,
               let parent = nodes[head] {
                let range = index..<head
                let lane = clear(parent.lane, across: range) ? parent.lane : firstClearLane(across: range)
                nodes[index] = Node(lane: lane, color: parent.color)
                largestLane = max(largestLane, lane)
                connect(index, to: head, via: lane, color: parent.color)
            } else {
                let lane = firstClearLane(across: index..<(index + 1))
                nodes[index] = Node(lane: lane, color: Self.unconnectedWorktreeColor)
                largestLane = max(largestLane, lane)
            }
        }

        let entries = zip(nodes, endpoints).map { Rows.Entry(node: $0.0!, endpoints: $0.1) }
        rows = Rows(entries: entries, transit: transit)
        laneCount = largestLane + 1
    }
}

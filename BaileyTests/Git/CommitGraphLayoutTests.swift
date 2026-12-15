import AppKit
import SwiftUI
import XCTest
@testable import Bailey

/// Verify the published links, not the graph's internal edge representation.
/// Each row is materialized once; contiguous through-rails become IndexSet ranges.
private struct GraphPathIndex {
    typealias Rail = CommitGraphLayout.Rail
    let nodes: [CommitGraphLayout.Node]
    private let outgoing: [[Rail]]
    private let incoming: [[Rail]]
    private let transit: [Rail: IndexSet]
    let firstIntersection: Int?

    init(_ rows: some Collection<CommitGraphLayout.Row>) {
        var nodes: [CommitGraphLayout.Node] = []
        var outgoing: [[Rail]] = []
        var incoming: [[Rail]] = []
        var transit: [Rail: IndexSet] = [:]
        var firstIntersection: Int?
        nodes.reserveCapacity(rows.count)
        outgoing.reserveCapacity(rows.count)
        incoming.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            nodes.append(row.node)
            var departures: [Rail] = []
            var arrivals: [Rail] = []
            for link in row.links {
                switch link {
                case .outgoing(let rail): departures.append(rail)
                case .depart(let from, let to, let color) where from == row.node.lane:
                    departures.append(.init(lane: to, color: color))
                case .incoming(let rail): arrivals.append(rail)
                case .arrive(let from, let to, let color) where to == row.node.lane:
                    arrivals.append(.init(lane: from, color: color))
                case .through(let rail):
                    transit[rail, default: IndexSet()].insert(index)
                    if firstIntersection == nil && rail.lane == row.node.lane {
                        firstIntersection = index
                    }
                default: break
                }
            }
            outgoing.append(departures)
            incoming.append(arrivals)
        }
        self.nodes = nodes
        self.outgoing = outgoing
        self.incoming = incoming
        self.transit = transit
        self.firstIntersection = firstIntersection
    }

    func connects(from child: Int, to parent: Int, color: Int) -> Bool {
        let between = (child + 1)..<parent
        return outgoing[child].contains { rail in
            rail.color == color && incoming[parent].contains(rail)
                && (between.isEmpty || transit[rail]?.contains(integersIn: between) == true)
        }
    }

    func assertConnected(from child: Int, to parent: Int, color: Int,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(connects(from: child, to: parent, color: color),
                      "Missing same-color path from row \(child) to real parent \(parent)",
                      file: file, line: line)
    }
}

@MainActor
class CommitGraphLayoutFixture: XCTestCase {
    fileprivate func commit(
        _ hash: String, parents: [String] = [],
        current: Bool = false
    ) -> GitStatusModel.RecentCommit {
        .init(
            hash: hash, shortHash: hash, subject: hash, author: "Test",
            date: .distantPast, parentHashes: parents,
            references: current ? [.init(kind: .currentBranch, name: "main")] : []
        )
    }

    fileprivate func outgoingRails(_ row: CommitGraphLayout.Row) -> [CommitGraphLayout.Rail] {
        row.links.compactMap {
            switch $0 {
            case .outgoing(let rail): rail
            case .depart(let from, let lane, let color) where from == row.node.lane:
                .init(lane: lane, color: color)
            default: nil
            }
        }
    }
}

@MainActor
final class CommitGraphLayoutTests: CommitGraphLayoutFixture {
    func testPagedParentRailPaintsThroughTheNativeCanvasInBothAppearances() throws {
        let history = [
            commit("left", parents: ["unloaded"]),
            commit("side", parents: ["base"]),
            commit("base", parents: ["root"]), commit("root"),
        ]
        let graph = CommitGraphLayout(commits: history)
        let rowHeight: CGFloat = 38
        let width: CGFloat = 64
        for (dark, expanded) in [(false, false), (true, false), (false, true), (true, true)] {
            let expansionHeight: CGFloat = expanded ? 76 : 0
            let theme = Theme.terminal(dark: dark)
            let palette = GitGraphPalette.resolved(theme: theme)
            let content = VStack(spacing: 0) {
                ForEach(Array(history.indices), id: \.self) { index in
                    CommitGraphRails(row: graph.rows[index], fontScale: 1, laneSpacing: 9)
                        .frame(width: width, height: rowHeight)
                    if expanded && index == 0 {
                        CommitGraphRails(bottomRails: graph.rows[index].bottomRails,
                                         fontScale: 1, laneSpacing: 9)
                            .frame(width: width, height: expansionHeight)
                    }
                }
            }
            .frame(width: width, height: rowHeight * CGFloat(history.count) + expansionHeight)
            .background(Color(nsColor: theme.backgroundNSColor))
            .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let expected = try XCTUnwrap(NSColor(palette.color(graph.rows[0].node.color))
                .usingColorSpace(.deviceRGB))
            let x = Int((8 + CGFloat(graph.rows[0].node.lane) * 9) * renderer.scale)
            for row in 1..<history.count {
                let y = Int((CGFloat(row) * rowHeight + rowHeight * 0.75 + expansionHeight) * renderer.scale)
                let actual = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.12)
                XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.12)
                XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.12)
            }
            let attachment = XCTAttachment(image: NSImage(cgImage: image, size: .zero))
            attachment.name = "Paged Git rail — dark=\(dark), expanded=\(expanded)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testLargeGraphProjectionAndRemoteReachabilityHaveMeasuredCost() {
        let history = (0..<5_000).map { index in
            commit("main-\(index)", parents: index == 4_999 ? [] : ["main-\(index + 1)"],
                   current: index == 0)
        }
        let stashes: [GitStatusModel.Stash] = (0..<120).map { index in
            .init(selector: "stash@{\(index)}", oid: "stash-\(index)",
                  message: "saved", baseHash: "main-\(index * 40)",
                  untrackedFilesHash: nil, author: "Tester", date: .distantPast)
        }
        let remoteNames = (0..<12).map { "remote-\($0)" }
        let refs = Dictionary(uniqueKeysWithValues: remoteNames.enumerated().map { index, remote in
            ("refs/remotes/\(remote)/main",
             GitStatusModel.GitRef(oid: "main-\(index * 350)", symbolic: nil,
                                   objectType: "commit"))
        })
        var assemble: [Double] = []
        var reachability: [Double] = []
        for _ in 0..<30 {
            let start = ProcessInfo.processInfo.systemUptime
            let projected = GitStatusModel.graphCommits(history, stashes: stashes)
            assemble.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(projected.count, 5_120)
            let remoteStart = ProcessInfo.processInfo.systemUptime
            let known = GitStatusModel.knownRemotesByCommit(
                history, refsByName: refs, remotes: remoteNames)
            reachability.append(ProcessInfo.processInfo.systemUptime - remoteStart)
            XCTAssertTrue(known["main-0"]?.contains("remote-0") == true)
        }
        print(String(format: "Git projection 5000 commits + 120 stashes: median %.4f s",
                     assemble.sorted()[15]))
        print(String(format: "Git reachability 5000 commits + 12 remotes: median %.4f s",
                     reachability.sorted()[15]))
    }

    func testThousandRowsWithThirtyParallelRefsDoNotCreatePhantomConnections() {
        let sideTips = (0..<30).map { index in
            commit("side-\(index)", parents: ["root"])
        }
        let main = (0..<970).map { index in
            commit("main-\(index)", parents: [
                index == 969 ? "root" : "main-\(index + 1)"
            ], current: index == 0)
        }
        let history = sideTips + main + [commit("root")]
        var timings: [Double] = []
        for _ in 0..<30 {
            let start = ProcessInfo.processInfo.systemUptime
            let layout = CommitGraphLayout(commits: history)
            timings.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(layout.laneCount, 31)
        }
        let sorted = timings.sorted()
        let graph = CommitGraphLayout(commits: history)
        let paths = GraphPathIndex(graph.rows)
        print(String(format: "Git graph %d rows, 31 lanes, n=%d: median %.3f s, p95 %.3f s, max %.3f s",
                     history.count, timings.count, sorted[15], sorted[28], sorted[29]))
        XCTAssertEqual(graph.rows.count, 1_001)
        XCTAssertEqual(graph.laneCount, 31)
        XCTAssertEqual(graph.knownHeadHistory.count, 971)
        for index in [0, 15, 29] {
            paths.assertConnected(from: index, to: 1_000,
                            color: graph.rows[index].node.color)
        }
        XCTAssertFalse(graph.knownHeadHistory.contains("side-0"))
    }

    func testFiveThousandLoadedCommitsWithOneHundredFiftyLanesStayConnected() {
        let tips = (0..<149).map { commit("tip-\($0)", parents: ["root"]) }
        let main = (0..<4_850).map { index in
            commit("main-\(index)", parents: [
                index == 4_849 ? "root" : "main-\(index + 1)"
            ], current: index == 0)
        }
        let history = tips + main + [commit("root")]
        let start = ProcessInfo.processInfo.systemUptime
        let graph = CommitGraphLayout(commits: history)
        print(String(format: "5000 Git rows / 150 lanes: %.3f s",
                     ProcessInfo.processInfo.systemUptime - start))
        let paths = GraphPathIndex(graph.rows)
        XCTAssertEqual(graph.rows.count, 5_000)
        XCTAssertEqual(graph.laneCount, 150)
        XCTAssertEqual(graph.knownHeadHistory.count, 4_851)
        for index in [0, 1, 74, 148] {
            paths.assertConnected(from: index, to: 4_999,
                            color: paths.nodes[index].color)
        }
        paths.assertConnected(from: 4_998, to: 4_999,
                        color: paths.nodes[4_998].color)
        XCTAssertNil(paths.firstIntersection, "No long-range rail may pass through an unrelated commit")
        let repeated = CommitGraphLayout(commits: history)
        XCTAssertEqual(paths.nodes, repeated.rows.indices.map(repeated.rows.node(at:)))
        XCTAssertEqual(graph.laneCount, repeated.laneCount)

        var cache = CommitGraphLayoutCache()
        let first = cache.layout(for: history)
        var reuseTimes: [Double] = []
        for _ in 0..<30 {
            let start = ProcessInfo.processInfo.systemUptime
            let reused = cache.layout(for: history)
            reuseTimes.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertTrue(first.rows === reused.rows)
        }
        print(String(format: "5000 Git rows / 150 lanes warm cache: median %.6f s, p95 %.6f s",
                     reuseTimes.sorted()[15], reuseTimes.sorted()[28]))
    }
}

@MainActor
final class CommitGraphTopologyTests: CommitGraphLayoutFixture {
    func testIndexedPathProofMatchesDirectRowScanForAllLinkRoles() {
        typealias Row = CommitGraphLayout.Row
        let rail = CommitGraphLayout.Rail(lane: 2, color: 3)
        let wrongColor = CommitGraphLayout.Rail(lane: 2, color: 4)
        let node = CommitGraphLayout.Node(lane: 1, color: 3)
        let departures: [[CommitGraphLayout.Link]] = [[], [.outgoing(rail)],
            [.depart(from: 1, to: 2, color: 3)], [.depart(from: 0, to: 2, color: 3)],
            [.outgoing(wrongColor)], [.outgoing(rail), .outgoing(wrongColor)]]
        let intermediate: [[CommitGraphLayout.Link]] = [[], [.through(rail)],
            [.through(wrongColor)], [.through(rail), .through(wrongColor)]]
        let arrivals: [[CommitGraphLayout.Link]] = [[], [.incoming(rail)],
            [.arrive(from: 2, to: 1, color: 3)], [.arrive(from: 2, to: 0, color: 3)],
            [.incoming(wrongColor)], [.incoming(rail), .incoming(wrongColor)]]
        for departure in departures {
            for first in intermediate {
                for second in intermediate {
                    for arrival in arrivals {
                        let rows = [Row(node: node, links: departure), Row(node: node, links: first),
                                    Row(node: node, links: second), Row(node: node, links: arrival)]
                        let indexed = GraphPathIndex(rows)
                        for child in 0..<rows.count {
                            for parent in (child + 1)..<rows.count {
                                for color in [3, 4] {
                                    let direct = outgoingRails(rows[child]).contains { rail in
                                        rail.color == color && rows[parent].links.contains { link in
                                            switch link {
                                            case .incoming(let value): value == rail
                                            case .arrive(let from, let to, let color):
                                                from == rail.lane && to == rows[parent].node.lane && color == rail.color
                                            default: false
                                            }
                                        } && ((child + 1)..<parent).allSatisfy {
                                            rows[$0].links.contains(.through(rail))
                                        }
                                    }
                                    XCTAssertEqual(indexed.connects(from: child, to: parent, color: color), direct)
                                }
                            }
                        }
                    }
                }
            }
        }
        let crossing = Row(node: .init(lane: rail.lane, color: 0), links: [.through(rail)])
        XCTAssertEqual(GraphPathIndex([crossing]).firstIntersection, 0)
    }

    func testPagedBranchesContinueTheirKnownParentEdgesToTheLoadedBoundary() throws {
        let history = [
            commit("left", parents: ["left-base"]),
            commit("detached", parents: ["detached-base"], current: true),
            commit("left-base", parents: ["common"]),
            commit("right", parents: ["right-base"]),
            commit("detached-base", parents: ["detached-older"]),
            commit("right-base", parents: ["common"]),
            commit("detached-older", parents: ["detached-root"]),
        ]
        let partial = CommitGraphLayout(commits: history)
        XCTAssertEqual(partial.rows.count, history.count, "Do not invent unloaded commit rows")
        XCTAssertEqual(partial.knownHeadHistory, ["detached", "detached-base", "detached-older"])
        for child in [2, 5, 6] {
            let rail = try XCTUnwrap(outgoingRails(partial.rows[child]).first)
            XCTAssertEqual(rail.color, partial.rows[child].node.color)
            for row in (child + 1)..<history.count {
                XCTAssertTrue(partial.rows[row].links.contains(.through(rail)))
                XCTAssertNotEqual(partial.rows[row].node.lane, rail.lane)
            }
            XCTAssertTrue(partial.rows[history.count - 1].bottomRails.contains(rail))
        }
        let full = CommitGraphLayout(commits: history + [
            commit("common", parents: ["root"]), commit("detached-root"), commit("root"),
        ])
        let paths = GraphPathIndex(full.rows)
        for child in [2, 5] {
            XCTAssertEqual(partial.rows[child].node, full.rows[child].node)
            paths.assertConnected(from: child, to: 7, color: partial.rows[child].node.color)
        }
        paths.assertConnected(from: 6, to: 8, color: partial.rows[6].node.color)
        XCTAssertTrue(full.rows.last?.bottomRails.isEmpty == true)
    }

    func testMissingMergeParentsKeepSeparateRailsWithoutCrossingLoadedNodes() {
        let history = [
            commit("merge", parents: ["main", "missing-a", "missing-b"], current: true),
            commit("other", parents: ["other-root"]),
            commit("main", parents: ["root"]),
            commit("other-root"),
            commit("root"),
        ]
        let graph = CommitGraphLayout(commits: history)
        let paths = GraphPathIndex(graph.rows)
        let rails = outgoingRails(graph.rows[0])
        XCTAssertEqual(rails.count, 3)
        let continued = rails.filter { graph.rows.last?.bottomRails.contains($0) == true }
        XCTAssertEqual(continued.count, 2)
        XCTAssertEqual(Set(continued.map(\.lane)).count, 2)
        for rail in continued {
            for row in 1..<history.count {
                XCTAssertTrue(graph.rows[row].links.contains(.through(rail)))
                XCTAssertNotEqual(graph.rows[row].node.lane, rail.lane)
            }
        }
        paths.assertConnected(from: 0, to: 2, color: graph.rows[0].node.color)
        XCTAssertFalse(graph.knownHeadHistory.contains("missing-a"))
        XCTAssertFalse(graph.knownHeadHistory.contains("missing-b"))
    }

    func testTrueRootsAndInvalidBackwardParentsDoNotCreateBoundaryRails() {
        for history in [
            [commit("root")],
            [commit("orphan"), commit("other-root")],
            [commit("earlier"), commit("invalid", parents: ["earlier"])],
        ] {
            let graph = CommitGraphLayout(commits: history)
            XCTAssertTrue(graph.rows.allSatisfy { $0.links.isEmpty })
            XCTAssertTrue(graph.rows.allSatisfy { $0.bottomRails.isEmpty })
        }
        let lastRowParent = CommitGraphLayout(commits: [
            commit("root"), commit("last", parents: ["unloaded"]),
        ])
        XCTAssertEqual(lastRowParent.rows[1].bottomRails,
                       [.init(lane: lastRowParent.rows[1].node.lane,
                              color: lastRowParent.rows[1].node.color)])
    }

    func testExpiredPathReleasesItsLaneButNotAColorStillInUse() {
        // At the 13th parallel tip, palette wrap reuses color 0. The
        // original path expires first; the wrapped path must still reserve it.
        let tips = (0..<13).map { index in
            commit("tip-\(index)", parents: [index == 0 ? "early-base" : "late-base"])
        }
        let commits = tips + [commit("early-base"), commit("later", parents: ["late-base"]),
                              commit("late-base")]
        let layout = CommitGraphLayout(commits: commits)
        let paths = GraphPathIndex(layout.rows)
        XCTAssertEqual(layout.rows[0].node, .init(lane: 0, color: 0))
        XCTAssertEqual(layout.rows[12].node, .init(lane: 12, color: 0))
        XCTAssertEqual(layout.rows[14].node, .init(lane: 0, color: 1))
        paths.assertConnected(from: 12, to: 15, color: 0)
        paths.assertConnected(from: 14, to: 15, color: 1)
    }

    func testWorktreeNodesUseRealHeadsWithoutBecomingCommitsOrChangingHeadAncestors() {
        let head = String(repeating: "a", count: 40)
        let root = String(repeating: "b", count: 40)
        let commits = [commit(head, parents: [root], current: true), commit(root)]
        let changes = [
            GitStatusModel.WorktreeChanges(
                path: "/tmp/main", branch: "main", headOID: head,
                entries: [.init(path: "file.txt", staged: ".", unstaged: "M")],
                isCurrent: true
            ),
            GitStatusModel.WorktreeChanges(
                path: "/tmp/worktree", branch: "feature", headOID: head,
                entries: [.init(path: "other.txt", staged: "?", unstaged: "?")],
                isCurrent: false
            )
        ]
        let rows = GitStatusModel.graphCommits(commits, stashes: [], worktrees: changes)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.compactMap(\.worktree).count, 2)
        XCTAssertTrue(rows.prefix(2).allSatisfy { $0.worktree != nil })
        XCTAssertEqual(rows.suffix(2).map(\.hash), [head, root])
        let layout = CommitGraphLayout(commits: rows)
        let paths = GraphPathIndex(layout.rows)
        XCTAssertEqual(layout.knownHeadHistory, Set([head, root]))
        XCTAssertEqual(layout.rows[0].node.color, layout.rows[2].node.color,
                       "Uncommitted changes must follow their HEAD color, not create another branch color")
        XCTAssertEqual(layout.rows[1].node.color, layout.rows[2].node.color,
                       "Two worktrees at the same HEAD must share that color")
        paths.assertConnected(from: 0, to: 2, color: layout.rows[0].node.color)
        paths.assertConnected(from: 1, to: 2, color: layout.rows[1].node.color)
        paths.assertConnected(from: 2, to: 3, color: layout.rows[2].node.color)
    }

    func testDirtyWorktreesAtDifferentHeadsInheritOnlyTheirOwnHistoryColors() throws {
        let base = String(repeating: "b", count: 40)
        let left = String(repeating: "a", count: 40)
        let right = String(repeating: "c", count: 40)
        let commits = [
            commit(left, parents: [base], current: true),
            commit(right, parents: [base]),
            commit(base),
        ]
        let trees = [
            GitStatusModel.WorktreeChanges(
                path: "/tmp/left", branch: "main", headOID: left,
                entries: [.init(path: "left.txt", staged: ".", unstaged: "M")],
                isCurrent: true
            ),
            GitStatusModel.WorktreeChanges(
                path: "/tmp/right", branch: "topic/极长的分支名称", headOID: right,
                entries: [.init(path: "right.txt", staged: "?", unstaged: "?")],
                isCurrent: false
            ),
        ]
        let graphCommits = GitStatusModel.graphCommits(commits, stashes: [], worktrees: trees)
        let graph = CommitGraphLayout(commits: graphCommits)
        let paths = GraphPathIndex(graph.rows)
        let original = CommitGraphLayout(commits: commits)
        for tree in trees {
            let source = try XCTUnwrap(graphCommits.firstIndex {
                $0.worktree?.path == tree.path
            })
            let parent = try XCTUnwrap(graphCommits.firstIndex {
                $0.hash == tree.headOID && $0.worktree == nil
            })
            let unmodifiedHead = try XCTUnwrap(commits.firstIndex {
                $0.hash == tree.headOID
            })
            XCTAssertEqual(graph.rows[source].node.color, graph.rows[parent].node.color)
            XCTAssertEqual(graph.rows[parent].node.color, original.rows[unmodifiedHead].node.color,
                           "Dirty worktrees must not recolor real Git history")
            paths.assertConnected(from: source, to: parent,
                            color: graph.rows[parent].node.color)
        }
    }

    func testUnknownWorktreeHeadRemainsVisibleWithoutInventingAParentLine() {
        let head = String(repeating: "c", count: 40)
        let missingHead = String(repeating: "d", count: 40)
        let orphan = GitStatusModel.WorktreeChanges(
            path: "/tmp/detached", branch: nil, headOID: missingHead,
            entries: [.init(path: "new.txt", staged: "?", unstaged: "?")],
            isCurrent: false
        )
        let rows = GitStatusModel.graphCommits([commit(head, current: true)],
                                                 stashes: [], worktrees: [orphan])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].worktree?.path, orphan.path)
        XCTAssertTrue(CommitGraphLayout(commits: rows).rows[0].links.isEmpty)
        XCTAssertEqual(CommitGraphLayout(commits: rows).rows[0].node.color,
                       CommitGraphLayout.unconnectedWorktreeColor,
                       "No loaded HEAD means a subdued neutral node, not an arbitrary branch color")
    }

    func testCheckoutDoesNotReassignExistingHistoryPaths() {
        let hashes = ["feature-newer", "feature-older", "main-head", "main-older", "base"]
        let parents = [["feature-older"], ["base"], ["main-older"], ["base"], []]
        func history(head: Int?) -> [GitStatusModel.RecentCommit] {
            hashes.indices.map { commit(hashes[$0], parents: parents[$0], current: head == $0) }
        }
        let original = CommitGraphLayout(commits: history(head: nil))
        XCTAssertEqual(original.rows.map(\.node.lane), [0, 0, 1, 1, 0])
        for head in hashes.indices {
            let graph = CommitGraphLayout(commits: history(head: head))
            XCTAssertEqual(graph.laneCount, original.laneCount)
            XCTAssertEqual(graph.rows.map(\.node), original.rows.map(\.node),
                           "HEAD decoration must not assign different lanes or colors")
            for index in hashes.indices {
                XCTAssertEqual(graph.rows[index].links, original.rows[index].links)
                XCTAssertEqual(graph.rows[index].bottomRails, original.rows[index].bottomRails)
            }
            XCTAssertTrue(graph.knownHeadHistory.contains(hashes[head]))
        }
    }

    func testVisibleDirtyWorktreesExtendTheirHeadRailWithoutSyntheticBranches() throws {
        let commits = [
            commit("feature", parents: ["base"]),
            commit("main", parents: ["base"], current: true),
            commit("base"),
        ]
        let worktrees = [
            GitStatusModel.WorktreeChanges(
                path: "/tmp/feat-one", branch: "feature", headOID: "feature",
                entries: [.init(path: "file", staged: ".", unstaged: "M")],
                isCurrent: false
            ),
            GitStatusModel.WorktreeChanges(
                path: "/tmp/feat-two", branch: nil, headOID: "feature",
                entries: [.init(path: "different", staged: "?", unstaged: "?")],
                isCurrent: false
            ),
            GitStatusModel.WorktreeChanges(
                path: "/tmp/main", branch: "main", headOID: "main",
                entries: [.init(path: "other", staged: "M", unstaged: ".")],
                isCurrent: true
            ),
        ]
        let rows = GitStatusModel.graphCommits(commits, stashes: [], worktrees: worktrees)
        let graph = CommitGraphLayout(commits: rows)
        let paths = GraphPathIndex(graph.rows)
        let real = CommitGraphLayout(commits: commits)
        for (index, commit) in commits.enumerated() {
            let loaded = try XCTUnwrap(rows.firstIndex {
                $0.hash == commit.hash && $0.worktree == nil && $0.stash == nil
            })
            XCTAssertEqual(graph.rows[loaded].node, real.rows[index].node,
                           "Display-only worktrees must not move or recolor real commits")
        }
        for tree in worktrees {
            let source = try XCTUnwrap(rows.firstIndex { $0.worktree?.path == tree.path })
            let parent = try XCTUnwrap(rows.firstIndex {
                $0.hash == tree.headOID && $0.worktree == nil
            })
            let headNode = graph.rows[parent].node
            XCTAssertEqual(graph.rows[source].node, headNode,
                           "Uncommitted changes are on the checked-out HEAD, not a new branch")
            let straight = CommitGraphLayout.Rail(lane: headNode.lane, color: headNode.color)
            XCTAssertTrue(graph.rows[source].links.contains(.outgoing(straight)))
            XCTAssertTrue(graph.rows[parent].links.contains(.incoming(straight)))
            XCTAssertFalse(graph.rows[source].links.contains {
                if case .depart = $0 { return true }
                return false
            }, "A dirty worktree must never bend to another lane")
            paths.assertConnected(from: source, to: parent, color: headNode.color)
        }
    }

    func testDirtyCheckoutAtSharedParentCannotBendRealFirstParentRail() throws {
        let commits = [
            commit("detached", parents: ["main"]),
            commit("topic", parents: ["main"]),
            commit("main", parents: ["older"], current: true),
            commit("older"),
        ]
        let worktrees = ["dirty-a", "dirty-b"].map { name in
            GitStatusModel.WorktreeChanges(
                path: "/tmp/" + name, branch: nil, headOID: "main",
                entries: [.init(path: "README", staged: ".", unstaged: "M")],
                isCurrent: false
            )
        }
        let clean = CommitGraphLayout(commits: commits)
        let rows = GitStatusModel.graphCommits(commits, stashes: [], worktrees: worktrees)
        let graph = CommitGraphLayout(commits: rows)
        let paths = GraphPathIndex(graph.rows)
        let parent = try XCTUnwrap(rows.firstIndex { $0.hash == "main" })
        let dirty = rows.indices.filter { rows[$0].worktree != nil }
        XCTAssertEqual(dirty, [2, 3])
        XCTAssertEqual(zip(rows, graph.rows).filter { $0.0.worktree == nil }.map { $0.1.node },
                       clean.rows.map(\.node))
        XCTAssertEqual(graph.laneCount, 3, "The sibling branches and grouped checkout state need only three rails")

        let main = graph.rows[parent].node
        let realRail = CommitGraphLayout.Rail(lane: main.lane, color: main.color)
        XCTAssertTrue(graph.rows[0].links.contains(.outgoing(realRail)))
        XCTAssertTrue(graph.rows[parent].links.contains(.incoming(realRail)))
        for index in dirty {
            XCTAssertTrue(graph.rows[index].links.contains(.through(realRail)))
            XCTAssertNotEqual(graph.rows[index].node.lane, main.lane,
                              "The state diamond cannot interrupt the ordinary first-parent line")
            XCTAssertEqual(graph.rows[index].node.color, main.color)
            paths.assertConnected(from: index, to: parent, color: main.color)
        }
        XCTAssertEqual(Set(dirty.map { graph.rows[$0].node.lane }).count, 1,
                       "Multiple dirty checkouts of the same HEAD share a single accessory rail")
        let side = graph.rows[1].node
        XCTAssertTrue(graph.rows[parent].links.contains(.arrive(from: side.lane, to: main.lane, color: side.color)),
                      "The legitimate second branch must still join its real parent")
        paths.assertConnected(from: 0, to: parent, color: main.color)
        paths.assertConnected(from: 1, to: parent, color: side.color)
    }

    func testDirtyCheckoutsCannotBendSecondAndThirdRailsBeforeTheirRealJoins() throws {
        let commits = [
            commit("a", parents: ["main"]),
            commit("b", parents: ["b-parent"]),
            commit("c", parents: ["c-parent"]),
            commit("b-parent", parents: ["main"]),
            commit("c-parent", parents: ["main"]),
            commit("main", current: true),
        ]
        let worktrees = ["b-parent", "c-parent"].map { head in
            GitStatusModel.WorktreeChanges(
                path: "/tmp/" + head, branch: nil, headOID: head,
                entries: [.init(path: "file", staged: ".", unstaged: "M")],
                isCurrent: false
            )
        }
        let rows = GitStatusModel.graphCommits(commits, stashes: [], worktrees: worktrees)
        let graph = CommitGraphLayout(commits: rows)
        let paths = GraphPathIndex(graph.rows)
        let main = try XCTUnwrap(rows.firstIndex { $0.hash == "main" })
        let clean = CommitGraphLayout(commits: commits)
        XCTAssertEqual(zip(rows, graph.rows).filter { $0.0.worktree == nil }.map { $0.1.node },
                       clean.rows.map(\.node))
        XCTAssertEqual(graph.laneCount, 4, "Disjoint dirty groups can reuse the fourth rail")
        paths.assertConnected(from: 0, to: main, color: graph.rows[0].node.color)
        for (index, head) in [(1, "b-parent"), (2, "c-parent")] {
            let target = try XCTUnwrap(rows.firstIndex { $0.hash == head })
            XCTAssertEqual(graph.rows[index].node.lane, index)
            let rail = CommitGraphLayout.Rail(lane: index, color: graph.rows[index].node.color)
            XCTAssertTrue(graph.rows[index].links.contains(.outgoing(rail)))
            XCTAssertTrue(graph.rows[target - 1].links.contains(.through(rail)))
            XCTAssertTrue(graph.rows[target].links.contains(.incoming(rail)))
            XCTAssertEqual(graph.rows[target - 1].node.lane, 3)
            XCTAssertTrue(graph.rows[main].links.contains(.arrive(from: index, to: 0, color: rail.color)))
            paths.assertConnected(from: index, to: target, color: rail.color)
            paths.assertConnected(from: target, to: main, color: rail.color)
        }

        let sameCheckout = worktrees[0]
        func relocate(to head: String) -> GitStatusModel.WorktreeChanges {
            .init(path: sameCheckout.path, branch: nil, headOID: head,
                  entries: sameCheckout.entries, isCurrent: false)
        }
        // Adding, removing, switching the same checkout's HEAD and displaying
        // an unloaded HEAD are state changes, not changes to the real DAG.
        for decoration in [[], [sameCheckout], [relocate(to: "c-parent")],
                           [relocate(to: "not-loaded"), worktrees[1]], worktrees] {
            let decorated = GitStatusModel.graphCommits(commits, stashes: [], worktrees: decoration)
            let layout = CommitGraphLayout(commits: decorated)
            let realRows = zip(decorated, layout.rows).filter { $0.0.worktree == nil }.map { $0.1 }
            XCTAssertEqual(realRows.map(\.node), clean.rows.map(\.node))
            XCTAssertEqual(realRows.map(\.bottomRails), clean.rows.map(\.bottomRails))
            XCTAssertEqual(realRows.map(outgoingRails), clean.rows.map(outgoingRails))
        }
    }

    func testDirtyRowCannotIntroduceADetourBetweenAdjacentRealMergeRows() throws {
        let commits = [
            commit("main-tip", parents: ["common"]),
            commit("merge", parents: ["side", "common"]),
            commit("common", parents: ["root"], current: true),
            commit("side", parents: ["root"]),
            commit("root"),
        ]
        let dirty = GitStatusModel.WorktreeChanges(
            path: "/tmp/state", branch: nil, headOID: "common",
            entries: [.init(path: "README", staged: ".", unstaged: "M")], isCurrent: false
        )
        let clean = CommitGraphLayout(commits: commits)
        let rows = GitStatusModel.graphCommits(commits, stashes: [], worktrees: [dirty])
        let graph = CommitGraphLayout(commits: rows)
        let paths = GraphPathIndex(graph.rows)
        let parent = try XCTUnwrap(rows.firstIndex { $0.hash == "common" })
        XCTAssertEqual(parent, 3)
        XCTAssertEqual(graph.rows[1].links, clean.rows[1].links,
                       "Inserting state in an empty gap cannot re-route a real merge edge")
        XCTAssertEqual(graph.rows[parent].node, clean.rows[2].node)
        XCTAssertTrue(graph.rows[parent].links.contains(.incoming(.init(lane: 0, color: 0))))
        XCTAssertEqual(graph.rows[parent - 1].node.lane, 2)
        paths.assertConnected(from: 1, to: parent, color: graph.rows[parent].node.color)
        paths.assertConnected(from: 1, to: parent + 1, color: graph.rows[1].node.color)
    }

    func testLinearHistoryUsesOneLaneAndEndsAtRoot() {
        let graph = CommitGraphLayout(commits: [
            commit("C", parents: ["B"], current: true),
            commit("B", parents: ["A"]),
            commit("A"),
        ])
        XCTAssertEqual(graph.laneCount, 1)
        XCTAssertEqual(graph.rows.map(\.node.lane), [0, 0, 0])
        XCTAssertTrue(graph.rows[0].links.contains(.outgoing(.init(lane: 0, color: 0))))
        XCTAssertTrue(graph.rows[1].links.contains(.incoming(.init(lane: 0, color: 0))))
        XCTAssertTrue(graph.rows[2].bottomRails.isEmpty)
    }

    func testOverlappingSideBranchesOccupyDistinctLanes() {
        let graph = CommitGraphLayout(commits: [
            commit("left", parents: ["root"]),
            commit("right", parents: ["root"]),
            commit("main", parents: ["root"], current: true),
            commit("root"),
        ])
        let paths = GraphPathIndex(graph.rows)
        XCTAssertEqual(Set(graph.rows.prefix(3).map(\.node.lane)).count, 3)
        XCTAssertEqual(graph.laneCount, 3)
        XCTAssertEqual(Set(graph.rows.prefix(3).map(\.node.color)).count, 3)
        for tip in 0..<3 {
            paths.assertConnected(from: tip, to: 3,
                            color: graph.rows[tip].node.color)
        }
    }

    func testMergeEdgesFollowRealParentsAcrossIntermediateRows() {
        let graph = CommitGraphLayout(commits: [
            commit("merge", parents: ["base", "side"], current: true),
            commit("side", parents: ["root"]),
            commit("base", parents: ["root"]),
            commit("root"),
        ])
        XCTAssertEqual(graph.rows.map(\.node.lane), [0, 1, 0, 0])
        XCTAssertTrue(graph.rows[0].links.contains(.depart(from: 0, to: 1, color: 1)))
        XCTAssertTrue(graph.rows[1].links.contains(.incoming(.init(lane: 1, color: 1))))
        XCTAssertTrue(graph.rows[2].links.contains(.through(.init(lane: 1, color: 1))))
        XCTAssertTrue(graph.rows[3].links.contains(.arrive(from: 1, to: 0, color: 1)))
        XCTAssertTrue(graph.rows[1].bottomRails.contains(.init(lane: 1, color: 1)))
    }

    func testSideBranchMergeConnectsBothActualParentsAtTheirNodes() {
        let graph = CommitGraphLayout(commits: [
            commit("tip", parents: ["main"], current: true),
            commit("merge", parents: ["side", "main"]),
            commit("main", parents: ["base"]),
            commit("side", parents: ["base"]),
            commit("base"),
        ])
        let paths = GraphPathIndex(graph.rows)
        let merge = graph.rows[1].node
        let main = graph.rows[2].node
        let side = graph.rows[3].node
        XCTAssertEqual(merge.color, side.color)
        XCTAssertNotEqual(merge.color, main.color)
        paths.assertConnected(from: 1, to: 3, color: side.color)
        paths.assertConnected(from: 1, to: 2, color: main.color)
        XCTAssertFalse(graph.rows[2].links.contains(.through(.init(
            lane: main.lane, color: side.color
        ))), "The side-branch edge must not pass through the unrelated main node")
    }

    func testCrossLaneMergeAvoidsPassingThroughUnrelatedCommitNodes() {
        let graph = CommitGraphLayout(commits: [
            commit("tip", parents: ["main-middle"], current: true),
            commit("merge", parents: ["side-older", "main-base"]),
            commit("main-middle", parents: ["main-base"]),
            commit("side-older", parents: ["root"]),
            commit("main-base", parents: ["root"]),
            commit("root"),
        ])
        let paths = GraphPathIndex(graph.rows)
        let side = graph.rows[3].node
        let main = graph.rows[4].node
        XCTAssertEqual(graph.laneCount, 3,
                       "Occupied endpoint lanes require a third, node-free transit lane")
        let rail = CommitGraphLayout.Rail(lane: 2, color: main.color)
        XCTAssertTrue(graph.rows[1].links.contains(.depart(
            from: graph.rows[1].node.lane, to: 2, color: main.color
        )))
        XCTAssertTrue(graph.rows[2].links.contains(.through(rail)))
        XCTAssertTrue(graph.rows[3].links.contains(.through(rail)))
        XCTAssertTrue(graph.rows[4].links.contains(.arrive(
            from: 2, to: main.lane, color: main.color
        )))
        for intermediate in 2...3 {
            XCTAssertNotEqual(graph.rows[intermediate].node.lane, rail.lane)
        }
        paths.assertConnected(from: 1, to: 3, color: side.color)
        paths.assertConnected(from: 1, to: 4, color: main.color)
    }

    func testMergeWithTwoParentsOnMainRailEndsAtEachParent() {
        let graph = CommitGraphLayout(commits: [
            commit("head", parents: ["near"], current: true),
            commit("merge", parents: ["deep", "near"]),
            commit("near", parents: ["middle"]),
            commit("middle", parents: ["deep"]),
            commit("deep", parents: ["root"]),
            commit("root"),
        ])
        let paths = GraphPathIndex(graph.rows)
        let merge = graph.rows[1].node
        let near = graph.rows[2].node
        let deep = graph.rows[4].node
        XCTAssertNotEqual(merge.color, near.color)
        XCTAssertEqual(deep.color, near.color)
        paths.assertConnected(from: 1, to: 4, color: merge.color)
        paths.assertConnected(from: 1, to: 2, color: near.color)
        XCTAssertTrue(graph.rows[2].links.contains(.incoming(.init(
            lane: near.lane, color: near.color
        ))), "The nearer parent gets its own edge without borrowing the side path")
        let sideRail = CommitGraphLayout.Rail(lane: merge.lane, color: merge.color)
        XCTAssertTrue(graph.rows[2].links.contains(.through(sideRail)))
        XCTAssertTrue(graph.rows[3].links.contains(.through(sideRail)))
        XCTAssertFalse(graph.rows[2].links.contains(.through(.init(
            lane: near.lane, color: merge.color
        ))))
    }

    func testMergeLinksUseTheJoinedBranchColorInsteadOfTheChildLane() {
        let graph = CommitGraphLayout(commits: [
            commit("tip", parents: ["main"], current: true),
            commit("merge", parents: ["side", "main"]),
            commit("main", parents: ["base"]),
            commit("side", parents: ["base"]),
            commit("base"),
        ])
        let paths = GraphPathIndex(graph.rows)
        let merge = graph.rows[1]
        let main = graph.rows[2]
        let side = graph.rows[3]
        XCTAssertNotEqual(merge.node.color, main.node.color)
        XCTAssertEqual(merge.node.color, side.node.color)
        paths.assertConnected(from: 1, to: 2, color: main.node.color)
        paths.assertConnected(from: 1, to: 3, color: side.node.color)
        XCTAssertTrue(merge.links.contains(.depart(
            from: merge.node.lane, to: main.node.lane, color: main.node.color
        )), "A merged-in branch must retain its own path color")
    }

    func testUnrelatedTipPrecedingHEADKeepsItsOwnPathColor() {
        let graph = CommitGraphLayout(commits: [
            commit("unrelated", parents: ["common"]),
            commit("checked-out", parents: ["common"], current: true),
            commit("common"),
        ])
        let paths = GraphPathIndex(graph.rows)
        XCTAssertEqual(graph.rows[0].node.color, 0)
        XCTAssertEqual(graph.rows[0].node.lane, 0)
        XCTAssertNotEqual(graph.rows[0].node.color, graph.rows[1].node.color)
        paths.assertConnected(from: 0, to: 2, color: graph.rows[0].node.color)
        paths.assertConnected(from: 1, to: 2, color: graph.rows[1].node.color)
        XCTAssertEqual(graph.knownHeadHistory, Set(["checked-out", "common"]))
    }

    func testPaginationPreservesOpenTipColorsAndLanes() {
        let initial = [
            commit("head", parents: ["A"], current: true),
            commit("other", parents: ["B"]),
        ]
        let partial = CommitGraphLayout(commits: initial)
        let more = CommitGraphLayout(commits: initial + [
            commit("A", parents: ["root"]),
            commit("B", parents: ["root"]),
            commit("root"),
        ])
        XCTAssertEqual(partial.rows.map(\.node), Array(more.rows.prefix(2)).map(\.node))
        XCTAssertFalse(more.rows[0].links.isEmpty)
        XCTAssertFalse(more.rows[1].links.isEmpty)
    }

    func testOctopusMergePreservesAllParentPathsAndColors() {
        let commits = [
            commit("merge", parents: ["main", "side-a", "side-b"], current: true),
            commit("side-a", parents: ["root"]),
            commit("side-b", parents: ["root"]),
            commit("main", parents: ["root"]),
            commit("root"),
        ]
        let graph = CommitGraphLayout(commits: commits)
        let paths = GraphPathIndex(graph.rows)
        for (offset, parent) in [3, 1, 2].enumerated() {
            let color = offset == 0 ? graph.rows[0].node.color : graph.rows[parent].node.color
            paths.assertConnected(from: 0, to: parent, color: color)
        }
        for node in graph.rows {
            for link in node.links {
                if case .through(let rail) = link {
                    XCTAssertNotEqual(rail.lane, node.node.lane,
                                      "An intermediate line must not pass through a commit node")
                }
            }
        }
    }

    func testStashNodesDoNotTakeOverRegularCommitPaths() throws {
        let oid = String(repeating: "f", count: 40)
        let base = "base"
        let stashOne = GitStatusModel.Stash(
            selector: "stash@{0}", oid: oid, message: "first", baseHash: base,
            untrackedFilesHash: nil, author: "Test", date: .distantPast
        )
        let stashTwo = GitStatusModel.Stash(
            selector: "stash@{1}", oid: oid, message: "second", baseHash: base,
            untrackedFilesHash: nil, author: "Test", date: .distantPast
        )
        let entries = GitStatusModel.graphCommits([
            commit("head", parents: [base], current: true), commit(base),
        ], stashes: [stashOne, stashTwo])
        let graph = CommitGraphLayout(commits: entries)
        let paths = GraphPathIndex(graph.rows)
        let head = try XCTUnwrap(entries.firstIndex { $0.hash == "head" })
        let ancestor = try XCTUnwrap(entries.firstIndex { $0.hash == base })
        let stashIndices = Array(entries.indices.filter { entries[$0].stash != nil })
        XCTAssertEqual(stashIndices.count, 2)
        XCTAssertNotEqual(entries[stashIndices[0]].id, entries[stashIndices[1]].id)
        XCTAssertEqual(graph.rows[head].node.lane, 0)
        XCTAssertEqual(graph.rows[head].node.color, 0)
        paths.assertConnected(from: head, to: ancestor, color: 0)
        for i in stashIndices {
            XCTAssertNotEqual(graph.rows[i].node.lane, graph.rows[head].node.lane)
            paths.assertConnected(from: i, to: ancestor, color: graph.rows[i].node.color)
        }

        let paged = GitStatusModel.graphCommits([commit("head", current: true)],
                                                stashes: [stashOne, stashTwo])
        let withoutBase = CommitGraphLayout(commits: paged)
        for index in paged.indices where paged[index].stash != nil {
            XCTAssertTrue(withoutBase.rows[index].links.isEmpty,
                          "A stash with unloaded base must not invent an edge")
        }
    }

    func testDeterministicCrossMergeHistoriesConnectEveryLoadedParent() {
        var state: UInt64 = 0xA0B1_C2D3_E4F5
        func roll(_ count: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state % UInt64(count))
        }
        for _ in 0..<6 {
            let count = 120
            let history: [GitStatusModel.RecentCommit] = (0..<count).map { index in
                guard index < count - 1 else { return commit("id-119") }
                let first = index + 1 + roll(count - index - 1)
                var parents = ["id-\(first)"]
                if index < count - 2 && roll(3) == 0 {
                    let second = index + 1 + roll(count - index - 1)
                    if second != first { parents.append("id-\(second)") }
                }
                if index < count - 3 && roll(12) == 0 {
                    let third = index + 1 + roll(count - index - 1)
                    if !parents.contains("id-\(third)") { parents.append("id-\(third)") }
                }
                return commit("id-\(index)", parents: parents, current: index == 0)
            }
            let graph = CommitGraphLayout(commits: history)
            let paths = GraphPathIndex(graph.rows)
            XCTAssertEqual(graph.rows.count, count)
            for (index, item) in history.enumerated() {
                for (offset, hash) in item.parentHashes.enumerated() {
                    let parent = Int(hash.dropFirst(3))!
                    let color = offset == 0
                        ? paths.nodes[index].color : paths.nodes[parent].color
                    paths.assertConnected(from: index, to: parent, color: color)
                }
            }
            XCTAssertNil(paths.firstIntersection, "Rails must not pass through unrelated commits")
        }
    }

    func testNonoverlappingMergeDetoursReuseTheSameFreeLane() {
        // Both extra parents are already reachable from each first parent.
        // Git permits these edges, and their transit intervals do not overlap.
        let commits = (0..<9).map { index -> GitStatusModel.RecentCommit in
            let first = index == 8 ? [] : ["n-\(index + 1)"]
            let other = index == 0 ? ["n-2"] : index == 4 ? ["n-6"] : []
            return commit("n-\(index)", parents: first + other, current: index == 0)
        }
        let graph = CommitGraphLayout(commits: commits)
        let paths = GraphPathIndex(graph.rows)
        XCTAssertEqual(Set(graph.rows.map(\.node.lane)), [0])
        paths.assertConnected(from: 0, to: 2, color: graph.rows[2].node.color)
        paths.assertConnected(from: 4, to: 6, color: graph.rows[6].node.color)
        XCTAssertEqual(graph.laneCount, 2,
                       "Two disjoint detours must reuse one transit lane, not grow the gutter")
    }

    func testUnloadedStashBasesDoNotReserveInvisibleRails() {
        let stashes = (0..<40).map { index in
            GitStatusModel.Stash(
                selector: "stash@{\(index)}",
                oid: String(format: "%040x", index + 1),
                message: "Saved work",
                baseHash: "missing-base",
                untrackedFilesHash: nil,
                author: "Tester", date: .distantPast
            )
        }
        let commits = GitStatusModel.graphCommits([
            commit("head", parents: ["not-yet-loaded"], current: true)
        ], stashes: stashes)
        let graph = CommitGraphLayout(commits: commits)
        XCTAssertEqual(commits.count, 41)
        XCTAssertEqual(Set(commits.compactMap { $0.stash?.id }).count, 40)
        let headRail = CommitGraphLayout.Rail(lane: graph.rows[0].node.lane, color: graph.rows[0].node.color)
        XCTAssertTrue(graph.rows.dropFirst().allSatisfy { $0.links == [.through(headRail)] },
                      "Stashes do not create outgoing edges, but must not interrupt a real commit's continuation")
        XCTAssertEqual(graph.laneCount, 2,
                       "Missing stash bases must not consume a new lane for each invisible edge")
    }

    func testThirtyParallelTipsReusePaletteWithoutOverlappingNodes() {
        let tips = (0..<30).map { commit("tip-\($0)", parents: ["root"]) }
        let graph = CommitGraphLayout(commits: tips + [commit("root")])
        let paths = GraphPathIndex(graph.rows)
        XCTAssertEqual(graph.laneCount, 30)
        XCTAssertEqual(Set(graph.rows.prefix(30).map(\.node.lane)).count, 30)
        XCTAssertEqual(Set(graph.rows.prefix(30).map(\.node.color)).count, 12)
        for tip in 0..<30 {
            paths.assertConnected(from: tip, to: 30, color: graph.rows[tip].node.color)
        }
    }

    func testThousandLinearCommitsDoNotCreateExtraLanes() {
        let commits = (0..<1_000).map { index in
            commit("commit-\(index)", parents: index == 999 ? [] : ["commit-\(index + 1)"])
        }
        let graph = CommitGraphLayout(commits: commits)
        XCTAssertEqual(graph.rows.count, 1_000)
        XCTAssertEqual(graph.laneCount, 1)
        XCTAssertTrue(graph.rows.allSatisfy { $0.node.color == 0 })
        XCTAssertTrue(graph.rows.last?.bottomRails.isEmpty == true)
    }

    func testCachedGraphLayoutReusesGeometryWhenHEADAndDecorationsChange() {
        var cache = CommitGraphLayoutCache()
        let original = [
            commit("head", parents: ["base"], current: true),
            commit("side", parents: ["base"]),
            commit("base"),
        ]
        let first = cache.layout(for: original)
        let reused = cache.layout(for: original)
        XCTAssertTrue(first.rows === reused.rows)
        XCTAssertEqual(first.knownHeadHistory, Set(["head", "base"]))

        let updated = [
            commit("head", parents: ["base"]),
            commit("side", parents: ["base"], current: true),
            commit("base"),
        ]
        let refreshed = cache.layout(for: updated)
        XCTAssertEqual(refreshed.knownHeadHistory, Set(["side", "base"]))
        XCTAssertEqual(refreshed.rows.map(\.node), first.rows.map(\.node))
        XCTAssertTrue(first.rows === refreshed.rows,
                       "Switching HEAD must reuse the existing rail geometry")
        XCTAssertTrue(refreshed.rows === cache.layout(for: updated).rows)
        let detached = GitStatusModel.RecentCommit(
            hash: "side", shortHash: "side", subject: "side", author: "Test",
            date: .distantPast, parentHashes: ["base"],
            references: [.init(kind: .detachedHead, name: "HEAD"), .init(kind: .tag, name: "v1")]
        )
        let annotated = [updated[0], detached, updated[2]]
        let reusedAnnotations = cache.layout(for: annotated)
        XCTAssertTrue(refreshed.rows === reusedAnnotations.rows)
        XCTAssertEqual(reusedAnnotations.knownHeadHistory, Set(["side", "base"]))

        // Parent or order changes must invalidate the cached geometry.
        let changed = [commit("head", parents: ["side"]), detached, updated[2]]
        let rewritten = cache.layout(for: changed)
        let fresh = CommitGraphLayout(commits: changed)
        XCTAssertEqual(rewritten.rows.map(\.node), fresh.rows.map(\.node))
        XCTAssertEqual(rewritten.rows.map(\.links), fresh.rows.map(\.links))
        XCTAssertTrue(reusedAnnotations.rows !== rewritten.rows)
        let reordered = [detached, updated[0], updated[2]]
        let reorderedLayout = cache.layout(for: reordered)
        XCTAssertEqual(reorderedLayout.rows.map(\.node), CommitGraphLayout(commits: reordered).rows.map(\.node))
        XCTAssertTrue(rewritten.rows !== reorderedLayout.rows)
    }

    func testOnlyLoadedGitAncestorsAreProvenReachableFromHEAD() {
        let graph = CommitGraphLayout(commits: [
            commit("tip", parents: ["main", "side"], current: true),
            commit("side", parents: ["base"]),
            commit("main", parents: ["base"]),
            commit("unrelated", parents: ["root"]),
            commit("base", parents: ["root"]),
            commit("root"),
        ])
        XCTAssertEqual(graph.knownHeadHistory,
                       Set(["tip", "side", "main", "base", "root"]))
        let withoutHead = CommitGraphLayout(commits: [
            commit("side", parents: ["root"]),
            commit("root"),
        ])
        XCTAssertTrue(withoutHead.knownHeadHistory.isEmpty,
                      "Visible refs are not proof that an unseen HEAD reaches a commit")
        let missingParent = CommitGraphLayout(commits: [
            commit("tip", parents: ["not-loaded"], current: true),
            commit("unrelated"),
        ])
        XCTAssertEqual(missingParent.knownHeadHistory, Set(["tip"]),
                       "Unknown ancestors cannot be inferred from a truncated page")
    }

    func testDetachedHeadHistoryUsesTheRealDetachedTip() {
        let detached = GitStatusModel.RecentCommit(
            hash: "detached", shortHash: "detached", subject: "Detached",
            author: "Test", date: .distantPast, parentHashes: ["root"],
            references: [.init(kind: .detachedHead, name: "HEAD")]
        )
        let graph = CommitGraphLayout(commits: [
            detached, commit("unrelated"), commit("root"),
        ])
        XCTAssertEqual(graph.knownHeadHistory, Set(["detached", "root"]))
    }

    func testEmptyHistoryDoesNotReserveAVisualLane() {
        let graph = CommitGraphLayout(commits: [])
        XCTAssertEqual(graph.laneCount, 0)
        XCTAssertTrue(graph.rows.isEmpty)
    }

    func testUnloadedHeadDoesNotInventMembershipOrReserveAColor() {
        // A paged Git history may omit HEAD while still showing unrelated branch commits.
        let graph = CommitGraphLayout(commits: [
            commit("other-tip", parents: ["other-parent"]),
            commit("other-parent", parents: ["unloaded-main"]),
        ])
        XCTAssertEqual(graph.laneCount, 1)
        XCTAssertEqual(graph.rows[0].node.color, 0,
                       "Palette starts at blue regardless of HEAD identity")
        XCTAssertEqual(graph.rows[0].node.lane, graph.rows[1].node.lane)
        XCTAssertEqual(graph.rows.count, 2)
        XCTAssertTrue(graph.knownHeadHistory.isEmpty)
        XCTAssertEqual(graph.rows[1].bottomRails, [.init(lane: 0, color: 0)],
                       "A real parent edge continues without implying unloaded HEAD membership")
    }

    func testPaginationKeepsVisibleLanesAndDoesNotInventParentNodes() {
        let prefix = [
            commit("main", parents: ["base"], current: true),
            commit("side", parents: ["root"]),
        ]
        let short = CommitGraphLayout(commits: prefix)
        XCTAssertEqual(short.rows.count, 2)
        XCTAssertEqual(short.rows[1].bottomRails, [
            .init(lane: short.rows[0].node.lane, color: short.rows[0].node.color),
            .init(lane: short.rows[1].node.lane, color: short.rows[1].node.color),
        ])
        let longer = CommitGraphLayout(commits: prefix + [
            commit("base", parents: ["root"]),
            commit("root"),
        ])
        XCTAssertEqual(short.rows.map(\.node), Array(longer.rows.prefix(2)).map(\.node))
        XCTAssertTrue(longer.rows[0].links.contains(.outgoing(.init(lane: 0, color: 0))))
    }

    func testGraphGutterLeavesRoomForCommitContentAtExtremeLaneCounts() {
        let widths: [CGFloat] = [48, 120, 150, 260, 320, 400, 420, 800]
        let scales: [CGFloat] = [9.0 / 14, 0.8, 1, 18.0 / 14, 1.6, 2]
        let laneCounts = [0, 1, 2, 12, 24, 30, 33, 100, 237, 1_000]
        for width in widths {
            for scale in scales {
                for lanes in laneCounts {
                    let spacing = CommitGraphRails.spacing(
                        lanes: lanes, viewportWidth: width, scale: scale)
                    let gutter = CommitGraphRails.gutter(
                        lanes: lanes, spacing: spacing, scale: scale)
                    let minimumNodeGutter = 16 * scale
                    XCTAssertTrue(spacing.isFinite && spacing >= 0,
                                  "Invalid spacing at \(width)pt, \(scale)x, \(lanes) lanes")
                    XCTAssertLessThanOrEqual(
                        gutter, max(width * 0.34, minimumNodeGutter) + 0.01,
                        "Commit title is displaced by \(lanes) lanes at \(width)pt / \(scale)x"
                    )
                    if width >= minimumNodeGutter {
                        XCTAssertLessThanOrEqual(gutter, width,
                                                 "Graph must not consume the whole sidebar")
                    }
                }
            }
        }
    }
}

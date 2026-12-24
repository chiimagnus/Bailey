import AppKit
import XCTest
@testable import Bailey

@MainActor
final class GitGraphPresentationTests: XCTestCase {
    private typealias Commit = GitStatusModel.RecentCommit
    private typealias Key = RecentCommitsView.GraphDisplayKey
    private typealias Cache = RecentCommitsView.GraphDisplayCache

    private func commit(_ hash: String, parents: [String] = []) -> Commit {
        .init(hash: hash, shortHash: hash, subject: hash, author: "Test",
              date: .distantPast, parentHashes: parents, references: [])
    }

    private func key(
        _ commits: [Commit], scope: String = "local", repository: String = "/repo",
        expanded: Set<String> = [], collapsed: Set<String> = [],
        historicalFiles: [String: GitStatusModel.HistoryFilesState] = [:]
    ) -> Key {
        .init(scope: scope, repository: repository, commits: commits,
              historicalFiles: historicalFiles, stashFiles: [:], expanded: expanded, collapsed: collapsed, mode: .tree)
    }

    private func prepare(_ key: Key, previous: Cache = Cache()) async throws -> Cache {
        let prepared = await Cache.prepare(key, previous: previous)
        return try XCTUnwrap(prepared)
    }

    func testMixedDisclosureTargetsKeepCommitAndDirectoryIdentitiesAndIgnoreFiles() async throws {
        let commits = [commit("head", parents: ["base"]), commit("base")]
        let input = key(commits, expanded: ["head"], historicalFiles: ["head": .loaded([
            .init(status: "M", path: "目录/item.txt", originalPath: nil)
        ])])
        let cache = try await prepare(input)
        let presentation = try XCTUnwrap(cache.presentation(for: input))
        let rows = presentation.display.navigation
        XCTAssertEqual(rows.count, 4)
        let directoryKey = GitStatusModel.historyFolderPrefix("/repo") + "head:目录"
        let selection = Set(rows.dropFirst().map(\.id))
        XCTAssertEqual(presentation.disclosures(in: selection.union(["stale"])), [
            .init(commitID: "head", folderKey: directoryKey), .init(commitID: "base")
        ])
        XCTAssertEqual(presentation.disclosures(in: [try XCTUnwrap(rows.first).id]), [.init(commitID: "head")])
    }

    func testGraphKeepsCompleteRenderedSnapshotUntilSameRepositoryUpdateIsReady() async throws {
        let commits = [commit("head", parents: ["base"]), commit("base")]
        let initial = key(commits)
        let first = try await prepare(initial)
        let firstPresentation = try XCTUnwrap(first.presentation(for: initial))
        let firstRun = try XCTUnwrap(firstPresentation.display.runs.first).id
        let dirty = GitStatusModel.WorktreeChanges(
            path: "/repo", branch: "main", headOID: "head",
            entries: [.init(path: "new.txt", staged: ".", unstaged: "?")], isCurrent: true
        )
        let dirtyCommits = GitStatusModel.graphCommits(commits, stashes: [], worktrees: [dirty])
        let changed = key(dirtyCommits)
        XCTAssertFalse(first.isPrepared(for: changed))
        let pending = first.presentation(for: changed)
        XCTAssertNotNil(pending, "A worktree change must not replace the whole graph with a spinner")
        XCTAssertEqual(pending?.key.commits, commits)
        XCTAssertEqual(pending?.display.navigation.map(\.id), firstPresentation.display.navigation.map(\.id))

        let second = try await prepare(changed, previous: first)
        let updated = try XCTUnwrap(second.presentation(for: changed))
        XCTAssertEqual(updated.key.commits, dirtyCommits)
        XCTAssertEqual(updated.display.navigation.map { updated.key.commits[$0.commitIndex].id },
                       dirtyCommits.map(\.id))
        XCTAssertEqual(updated.display.runs.first?.id, firstRun,
                       "Adding a worktree node must not remount all existing commit rows")

        let rewritten = key([commit("new-head", parents: ["base"]), commit("base")])
        XCTAssertEqual(second.presentation(for: rewritten)?.key.commits, dirtyCommits)
        let third = try await prepare(rewritten, previous: second)
        let final = try XCTUnwrap(third.presentation(for: rewritten))
        XCTAssertEqual(final.key.commits, rewritten.commits)
        XCTAssertEqual(final.display.navigation.map { final.key.commits[$0.commitIndex].id },
                       rewritten.commits.map(\.id))
        XCTAssertEqual(final.display.runs.first?.id, firstRun)
        XCTAssertNil(third.presentation(for: key(commits, scope: "ssh:other")))
        XCTAssertNil(third.presentation(for: key(commits, repository: "/other")))
    }

    func testWorktreeDisclosureIsolatesSectionsOtherCheckoutsAndHistory() async throws {
        let file = "src/nested/a.swift"
        let current = GitStatusModel.WorktreeChanges(path: "/repo", branch: "main", headOID: "head",
            entries: [.init(path: file, staged: "M", unstaged: "M"),
                      .init(path: "src/peer.swift", staged: ".", unstaged: "M"),
                      .init(path: "src/conflict.swift", staged: "U", unstaged: "U", isConflict: true)], isCurrent: true)
        let linked = GitStatusModel.WorktreeChanges(path: "/checkout:two", branch: "test", headOID: "head",
            entries: [.init(path: file, staged: "M", unstaged: "M")], isCurrent: false)
        let commits = GitStatusModel.graphCommits([commit("head")], stashes: [], worktrees: [current, linked])
        let history = ["head": GitStatusModel.HistoryFilesState.loaded([
            Commit.FileChange(status: "M", path: file, originalPath: nil),
        ])]
        let expanded = Set(commits.map(\.id))
        let baseline = key(commits, expanded: expanded, historicalFiles: history)
        let first = try await prepare(baseline)
        let visible = try XCTUnwrap(first.presentation(for: baseline)).display.navigation
        let collapse = try XCTUnwrap(visible.compactMap { row -> String? in
            guard commits[row.commitIndex].worktree?.path == current.path,
                  case .folder(let node, let disclosure) = row.content, node.path == "src"
            else { return nil }
            return disclosure
        }.first)
        let folded = key(commits, expanded: expanded, collapsed: [collapse], historicalFiles: history)
        let next = try await prepare(folded, previous: first)
        let rows = try XCTUnwrap(next.presentation(for: folded)).display.navigation
        let visibleCurrentFiles = rows.compactMap { row -> String? in
            if case .worktreeFile(let worktree, let entry, _, _, _, _) = row.content,
               worktree.path == current.path { return entry.path }
            return nil
        }
        XCTAssertEqual(visibleCurrentFiles.sorted(), [file, file, "src/peer.swift"].sorted(),
                       "Collapsing the conflict folder keeps staged and unstaged rows visible")
        XCTAssertEqual(rows.filter { row in
            guard commits[row.commitIndex].worktree?.path == current.path,
                  case .folder(let node, _) = row.content
            else { return false }
            return !node.isExpanded
        }.count, 1)
        XCTAssertEqual(rows.filter { row in
            if case .worktreeFile(let worktree, _, _, _, _, _) = row.content { return worktree.path == linked.path }
            return false
        }.count, 2)
        XCTAssertTrue(rows.contains { if case .historicalFile = $0.content { return true }; return false })
    }

    func testExpandedCommitInsertsDetailsWithoutAddingAKeyboardStop() async throws {
        let commits = [commit("head", parents: ["base"]), commit("base")]
        let before = key(commits)
        let first = try await prepare(before)
        let collapsed = try XCTUnwrap(first.presentation(for: before)?.display)
        let after = key(commits, expanded: ["head"])
        let next = try await prepare(after, previous: first)
        let expanded = try XCTUnwrap(next.presentation(for: after)?.display)
        let id = after.prefix + "base"
        XCTAssertEqual(expanded.runs.flatMap { $0.rows.map(\.height) }, [.commit, .details, .commit])
        let loading = key(commits, expanded: ["head"], historicalFiles: ["head": .loading])
        let loadingCache = try await prepare(loading, previous: next)
        let pending = try XCTUnwrap(loadingCache.presentation(for: loading)?.display)
        XCTAssertEqual(pending.runs.flatMap { $0.rows.map(\.height) }, [.commit, .details, .commit])
        let file = Commit.FileChange(status: "M", path: "README.md", originalPath: nil)
        let resolved = key(commits, expanded: ["head"], historicalFiles: ["head": .loaded([file])])
        let resolvedCache = try await prepare(resolved, previous: loadingCache)
        let fileRow = try XCTUnwrap(resolvedCache.presentation(for: resolved)?.display.navigation.first {
            if case .historicalFile = $0.content { return true }
            return false
        })
        XCTAssertEqual(fileRow.parent, resolved.prefix + "head")
        XCTAssertEqual(expanded.navigationIDs, collapsed.navigationIDs)
        let withoutMessage = key(commits, expanded: ["head"])
        let noBody = try await prepare(withoutMessage, previous: first)
        XCTAssertTrue(try XCTUnwrap(noBody.presentation(for: withoutMessage)).display.runs.contains { $0.height == .details },
                      "A subject-only commit still displays its timestamp and change totals")
        let paged = key(commits + [commit("older")], expanded: ["head"])
        let pagedCache = try await prepare(paged, previous: next)
        let pagedDisplay = try XCTUnwrap(pagedCache.presentation(for: paged)?.display)
        XCTAssertEqual(pagedDisplay.runs.first { $0.height == .details }?.id,
                       expanded.runs.first { $0.height == .details }?.id)
        for scale: CGFloat in [0.8, 1, 1.5] {
            let position = try XCTUnwrap(expanded.positions[id])
            let previous = try XCTUnwrap(collapsed.positions[id])
            XCTAssertEqual(position.offset(at: scale, messageHeight: 13 * scale)
                            - previous.offset(at: scale, messageHeight: 0),
                           13 * scale, accuracy: 0.001)
        }
    }

    func testGraphRetainsExistingRunWhenPrependingOrAppendingHistory() async throws {
        let initial = key([commit("head", parents: ["base"]), commit("base")])
        let first = try await prepare(initial)
        let firstID = try XCTUnwrap(first.presentation(for: initial)?.display.runs.first?.id)
        let added = key([commit("new", parents: ["head"])] + initial.commits)
        let second = try await prepare(added, previous: first)
        XCTAssertEqual(second.presentation(for: added)?.display.runs.first?.id, firstID)
        let paged = key(added.commits + [commit("older")])
        let third = try await prepare(paged, previous: second)
        XCTAssertEqual(third.presentation(for: paged)?.display.runs.first?.id, firstID)
    }

    func testPointerSelectionRejectsUnrelatedKeyboardAndWindowEvents() throws {
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 100, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { window.close(); other.close() }
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.shift], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "A", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        func click(_ target: NSWindow) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero,
                modifierFlags: [.shift, .command], timestamp: 0, windowNumber: target.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        XCTAssertTrue(TreePointerSelection.modifiers(event: key, window: window).isEmpty)
        XCTAssertTrue(TreePointerSelection.modifiers(event: try click(other), window: window).isEmpty)
        XCTAssertTrue(TreePointerSelection.modifiers(event: nil, window: window).isEmpty)
        XCTAssertEqual(TreePointerSelection.modifiers(event: try click(window), window: window), [.shift, .command])
    }

}

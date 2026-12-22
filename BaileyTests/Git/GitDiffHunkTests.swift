import AppKit
import Foundation
import XCTest
@testable import Bailey

@MainActor
final class GitDiffHunkTests: XCTestCase {
    func testHunkActionsAttachToTheTopEdgeAtTheRightOfTheViewport() throws {
        let viewport = CGRect(x: 30, y: 0, width: 300, height: 200)
        let hunk = CGRect(x: 30, y: 80, width: 300, height: 40)
        let result = try XCTUnwrap(DiffHunkControlsPlacement.resolve(
            hunk: hunk, viewport: viewport, size: CGSize(width: 90, height: 20),
            occupied: [], caret: nil
        ))
        XCTAssertEqual(result.frame, CGRect(x: 230, y: 100, width: 90, height: 20))
        XCTAssertEqual(result.attachment, .top)
    }

    func testHunkActionsMoveAroundTheCaretAndDoNotBorrowAnotherHunksRow() throws {
        let viewport = CGRect(x: 0, y: 0, width: 300, height: 200)
        let hunk = CGRect(x: 0, y: 80, width: 300, height: 40)
        let caret = CGRect(x: 265, y: 100, width: 4, height: 20)
        let size = CGSize(width: 90, height: 20)
        let above = try XCTUnwrap(DiffHunkControlsPlacement.resolve(
            hunk: hunk, viewport: viewport, size: size, occupied: [], caret: caret
        ))
        XCTAssertEqual(above.frame.minY, 120)
        XCTAssertEqual(above.attachment, .bottom)
        let adjacent = CGRect(x: 0, y: 120, width: 300, height: 60)
        let bottom = try XCTUnwrap(DiffHunkControlsPlacement.resolve(
            hunk: hunk, viewport: viewport, size: size, occupied: [adjacent], caret: caret
        ))
        XCTAssertEqual(bottom.frame.minY, 80)
        XCTAssertEqual(bottom.attachment, .bottom)
    }

    func testPartlyScrolledHunkKeepsControlsInsideTheViewportAndOutOfTheGutter() throws {
        let viewport = CGRect(x: 31, y: 0, width: 300, height: 200)
        let hunk = CGRect(x: 31, y: 195, width: 300, height: 40)
        let size = CGSize(width: 90, height: 20)
        let result = try XCTUnwrap(DiffHunkControlsPlacement.resolve(
            hunk: hunk, viewport: viewport, size: size,
            occupied: [], caret: nil
        ))
        XCTAssertEqual(result.frame.maxY, viewport.maxY)
        XCTAssertEqual(result.attachment, .top)
        XCTAssertNil(DiffHunkControlsPlacement.resolve(
            hunk: hunk, viewport: CGRect(x: 31, y: 0, width: 98, height: 200),
            size: size, occupied: [], caret: nil
        ))
        XCTAssertNil(DiffHunkControlsPlacement.resolve(
            hunk: hunk, viewport: viewport, size: size,
            occupied: [], caret: CGRect(x: 259, y: 185, width: 4, height: 14)
        ))
    }

    private struct Repository {
        let root = FileManager.default.temporaryDirectory.appending(path: "BaileyHunks-" + UUID().uuidString)
        let name: String
        var file: URL { root.appending(path: name) }

        func git(_ args: String...) throws -> Data {
            let result = GitCommandExecution.runData(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            if result.status != 0 { throw CocoaError(.fileWriteUnknown) }
            return result.stdout
        }

        func write(_ text: String) throws { try Data(text.utf8).write(to: file, options: .atomic) }
        func index() throws -> Data { try git("show", ":" + name) }

        @MainActor func open(_ source: DiffTab.Source, untracked: Bool = false) async throws -> DiffTab {
            let tab = DiffTab(repoRoot: root.path, path: name, source: source, untracked: untracked,
                              origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            for _ in 0..<500 {
                if !tab.isLoading,
                   source.isPlainRevision || tab.display != nil || tab.error != nil || !tab.hasChanges { return tab }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Diff snapshot never became ready")
            throw CocoaError(.fileReadUnknown)
        }
    }

    private func repository(
        _ start: String, normalize: Bool = false, name: String = "- hunk [数据]\nfile.txt"
    ) throws -> Repository {
        let repo = Repository(name: name)
        try FileManager.default.createDirectory(at: repo.file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try initializeGitFixture(in: repo.root, name: "Hunk Tests", email: "hunks@example.test",
                                 initArguments: [], additionalConfig: """
            [core]
                autocrlf = \(normalize ? "true" : "false")
            [apply]
                ignoreWhitespace = change
                whitespace = fix
            """)
        try repo.write(start)
        _ = try repo.git("add", "--", repo.name)
        _ = try repo.git("commit", "-qm", "baseline")
        addTeardownBlock { try FileManager.default.removeItem(at: repo.root) }
        return repo
    }

    private func request(_ action: GitDiffHunk.Action, in tab: DiffTab, at index: Int = 0) throws -> GitDiffHunk.Request {
        let hunks = try XCTUnwrap(tab.display?.hunks)
        XCTAssertTrue(hunks.indices.contains(index))
        return try XCTUnwrap(hunks.indices.contains(index) ? tab.hunkRequest(action, hunk: hunks[index]) : nil)
    }

    private func perform(
        _ request: GitDiffHunk.Request, in repo: Repository, current: @MainActor () -> Bool = { true }
    ) async -> Int32 {
        let result = await DiffTab.performHunkMutation(request, root: repo.root.path,
                                                       backend: LocalWorkspaceBackend.shared, isCurrent: current)
        if result.status != 0 { print(result.stderr) }
        return result.status
    }

    private func attachEditor(_ tab: DiffTab) throws -> DiffTextView {
        let surface = tab.mountNativeSurface()
        surface.frame = NSRect(x: 0, y: 0, width: 940, height: 600)
        surface.render()
        return try XCTUnwrap(surface.subviews.compactMap { ($0 as? DiffCodePaneView)?.textView }
            .first(where: \.isEditable))
    }

    func testStageRestoreAndUnstageOneOfSeveralChangesOnTheirActualSides() async throws {
        let middle = (0..<14).map { "unchanged-\($0)\n" }.joined()
        let original = "first HEAD\n" + middle + "last HEAD\n"
        let indexed = "first INDEX\n" + middle + "last HEAD\n"
        let working = "first WORKTREE\n" + middle + "last WORKTREE\n"
        let repo = try repository(original)
        try repo.write(indexed)
        _ = try repo.git("add", "--", repo.name)
        try repo.write(working)

        let first = try await repo.open(.worktree)
        XCTAssertEqual(first.display?.hunks.count, 2)
        let editor = try attachEditor(first)
        let restore = try request(.restore, in: first)
        let applied = await first.restoreHunk(restore, isCurrent: { true })
        XCTAssertTrue(applied)
        let restored = "first INDEX\n" + middle + "last WORKTREE\n"
        XCTAssertEqual(editor.string, restored)
        XCTAssertTrue(first.isDirty)
        XCTAssertEqual(try repo.index(), Data(indexed.utf8))
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, working)
        XCTAssertFalse(first.isDirty)
        editor.undoManager?.redo()
        XCTAssertEqual(editor.string, restored)
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))
        editor.undoManager?.undo()

        let second = try await repo.open(.worktree)
        let stage = try request(.stage, in: second)
        let stageStatus = await perform(stage, in: repo)
        XCTAssertEqual(stageStatus, 0)
        XCTAssertEqual(try repo.index(), Data(("first WORKTREE\n" + middle + "last HEAD\n").utf8))
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))

        let onlyRemaining = try await repo.open(.worktree)
        let lastStatus = await perform(try request(.stage, in: onlyRemaining), in: repo)
        XCTAssertEqual(lastStatus, 0)
        let staged = try await repo.open(.staged)
        XCTAssertEqual(staged.display?.hunks.count, 2)
        XCTAssertEqual(staged.hunkSnapshot?.actions, [.unstage])
        let unstageStatus = await perform(try request(.unstage, in: staged), in: repo)
        XCTAssertEqual(unstageStatus, 0)
        XCTAssertEqual(try repo.index(), Data(("first HEAD\n" + middle + "last WORKTREE\n").utf8))
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))
        XCTAssertEqual(try repo.git("show", "HEAD:" + repo.name), Data(original.utf8))
    }

    func testEmptyAndMissingFinalLineAndNormalizedCRLFKeepExactBytes() async throws {
        let cases = [
            ("", "first\n", "", "first\n", false),
            ("old\n", "", "old\n", "", false),
            ("same\nlast", "same\nlast\n", "same\nlast", "same\nlast\n", false),
            ("preserve\r\nold\r\n", "preserve\r\nnew \r\n", "preserve\r\nold\r\n", "preserve\nnew \n", true),
            ("before\né\n", "before\ne\u{301}\n", "before\né\n", "before\ne\u{301}\n", false),
        ]
        for (old, new, restored, staged, normalize) in cases {
            let repo = try repository(old, normalize: normalize)
            try repo.write(new)
            let tab = try await repo.open(.worktree)
            let originalIndex = try repo.index()
            let editor = try attachEditor(tab)
            let applied = await tab.restoreHunk(try request(.restore, in: tab), isCurrent: { true })
            XCTAssertTrue(applied, "\(old.debugDescription) → \(new.debugDescription)")
            XCTAssertEqual(try repo.index(), originalIndex)
            XCTAssertEqual(Data(editor.string.utf8), Data(restored.utf8))
            XCTAssertEqual(try Data(contentsOf: repo.file), Data(new.utf8))
            editor.undoManager?.undo()
            XCTAssertEqual(Data(editor.string.utf8), Data(new.utf8))
            let reread = try await repo.open(.worktree)
            let stageStatus = await perform(try request(.stage, in: reread), in: repo)
            XCTAssertEqual(stageStatus, 0)
            XCTAssertEqual(try repo.index(), Data(staged.utf8))
            XCTAssertEqual(try Data(contentsOf: repo.file), Data(new.utf8))
        }
    }

    func testRestoreEndingDoesNotMatchDifferentBytesOrMixedSeparators() async {
        let native = String(repeating: "e\u{301} 日本語 👩🏽‍💻\r\n", count: 1_200)
        let normalized = String(repeating: "e\u{301} 日本語 👩🏽‍💻\n", count: 1_200)
        let cases: [(String, String, String?)] = [
            ("", "", "\n"),
            ("a\rb\r\n", "a\rb\r\n", "\n"),
            ("\r\n\r\n", "\n\n", "\r\n"),
            ("a\r\nb", "a\nb", "\r\n"),
            ("a\r\nb\nc", "a\nb\nc", nil),
            ("a\r\nb\r", "a\nb", nil),
            ("a\r\r\nb", "a\r\nb", nil),
            ("a\r\nb", "a\nb\n", nil),
            ("a\r\nb", "a\n", nil),
            ("a\r\nb", "", nil),
            ("", "\n", nil),
            ("a\r\né", "a\ne\u{301}", nil),
            (native + "EOF", normalized + "EOF", "\r\n"),
            (native + "\nEOF", normalized + "\nEOF", nil),
        ]
        for (raw, canonical, ending) in cases {
            for cocoa in [false, true] {
                let original = cocoa ? NSTextStorage(string: raw).string : raw
                let normalized = cocoa ? NSTextStorage(string: canonical).string : canonical
                let result = await GitDiffHunk.restoreEnding(raw: original, canonical: normalized)
                XCTAssertEqual(result, ending, "length: \(raw.utf16.count), Cocoa: \(cocoa)")
            }
        }
    }

    func testOldRequestAndCompetingIndexAreRejectedWithoutMatchingAnotherBlock() async throws {
        let original = "repeat\nold\nrepeat\nseparator\nrepeat\nold\nrepeat\n"
        let working = "repeat\nnew\nrepeat\nseparator\nrepeat\nold\nrepeat\n"
        let repo = try repository(original)
        try repo.write(working)
        let tab = try await repo.open(.worktree)
        let stage = try request(.stage, in: tab)
        let editor = try attachEditor(tab)
        let restore = try request(.restore, in: tab)
        let rival = "repeat\nold\nrepeat\nextra\n" + original
        // Modify the index after the final metadata read, just before the Git write.
        let rejected = await perform(stage, in: repo, current: {
            try? repo.write(rival)
            _ = try? repo.git("add", "--", repo.name)
            try? repo.write(working)
            return true
        })
        XCTAssertNotEqual(rejected, 0)
        XCTAssertEqual(try repo.index(), Data(rival.utf8))
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))
        let staleIndex = await tab.restoreHunk(restore, isCurrent: { true })
        XCTAssertFalse(staleIndex)
        XCTAssertEqual(editor.string, working)
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))

        try repo.write(original)
        _ = try repo.git("add", "--", repo.name)
        try repo.write(working)
        try repo.write(rival + "external\n")
        let changedFile = await tab.restoreHunk(restore, isCurrent: { true })
        XCTAssertFalse(changedFile)
        XCTAssertEqual(editor.string, working)
        XCTAssertEqual(try repo.index(), Data(original.utf8))
        XCTAssertEqual(try Data(contentsOf: repo.file), Data((rival + "external\n").utf8))
        let noLongerCurrent = await perform(stage, in: repo, current: { false })
        XCTAssertNotEqual(noLongerCurrent, 0)
        XCTAssertEqual(try repo.index(), Data(original.utf8))
    }

    func testLateIndexSymlinkIsNotStagedAsARegularFile() async throws {
        let repo = try repository("old")
        let working = Data("new".utf8)
        try working.write(to: repo.file)
        let tab = try await repo.open(.worktree)
        let stage = try request(.stage, in: tab)
        let rejectedStage = await perform(stage, in: repo, current: {
            try? FileManager.default.removeItem(at: repo.file)
            try? FileManager.default.createSymbolicLink(atPath: repo.file.path, withDestinationPath: "old")
            _ = try? repo.git("add", "--", repo.name)
            try? FileManager.default.removeItem(at: repo.file)
            try? working.write(to: repo.file)
            return true
        })
        XCTAssertNotEqual(rejectedStage, 0)
        let indexed = String(decoding: try repo.git("ls-files", "--stage", "-z", "--", repo.name), as: UTF8.self)
        XCTAssertTrue(indexed.hasPrefix("120000 "))
        XCTAssertEqual(try repo.index(), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: repo.file), working)
    }

    func testRestoreOnlyChangesTheRequestedEditorAndNotAnotherDraftOrDisk() async throws {
        let repo = try repository("from index\n")
        let working = "from disk\n"
        try repo.write(working)
        let tab = try await repo.open(.worktree)
        let editor = try attachEditor(tab)
        let other = try await repo.open(.worktree)
        let otherEditor = try attachEditor(other)
        XCTAssertTrue(otherEditor.replaceDocumentText(in: NSRange(location: 0, length: 0), with: "unrelated draft\n"))
        let request = try request(.restore, in: tab)
        let abandoned = await tab.restoreHunk(request, isCurrent: { false })
        XCTAssertFalse(abandoned)
        XCTAssertEqual(editor.string, working)
        let applied = await tab.restoreHunk(request, isCurrent: { true })
        XCTAssertTrue(applied)
        XCTAssertEqual(editor.string, "from index\n")
        XCTAssertEqual(otherEditor.string, "unrelated draft\n" + working)
        XCTAssertEqual(try Data(contentsOf: repo.file), Data(working.utf8))
        XCTAssertEqual(try repo.index(), Data("from index\n".utf8))
    }

    func testExternalWriteAfterRestoreKeepsBothTheEditedDraftAndNewDiskBytes() async throws {
        let repo = try repository("from index\n")
        let working = "worktree before restore\n"
        try repo.write(working)
        let tab = try await repo.open(.worktree)
        let editor = try attachEditor(tab)
        let applied = await tab.restoreHunk(try request(.restore, in: tab), isCurrent: { true })
        XCTAssertTrue(applied)
        try repo.write("external version\n")
        await tab.save()
        XCTAssertNotNil(tab.saveError)
        XCTAssertTrue(tab.isDirty)
        XCTAssertEqual(editor.string, "from index\n")
        XCTAssertEqual(try Data(contentsOf: repo.file), Data("external version\n".utf8))
    }

    func testUnreadableAndUntrackedAndHistoricalContentDoNotGainWriteActions() async throws {
        let repo = try repository("initial\n")
        try Data([0, 1, 2]).write(to: repo.file)
        let binary = try await repo.open(.worktree)
        XCTAssertNotNil(binary.error)
        XCTAssertNil(binary.hunkSnapshot)
        try repo.write("untracked file contents\n")
        _ = try repo.git("rm", "--cached", "--", repo.name)
        XCTAssertTrue(String(decoding: try repo.git("status", "--short"), as: UTF8.self).contains("?? "))
        let untracked = try await repo.open(.worktree, untracked: true)
        XCTAssertNil(untracked.hunkSnapshot)
        let revision = try await repo.open(.revision(hash: "HEAD"))
        XCTAssertNil(revision.hunkSnapshot)
        XCTAssertFalse(revision.canOperateOnHunks)
    }
}

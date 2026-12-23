import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class NativeGitHistoryFileTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    private func repository(objectFormat: String? = nil) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-history-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitFixture(in: directory, name: "History", email: "history@example.invalid",
                                 hooksPath: "/dev/null",
                                 initArguments: ["-b", "main"] + (objectFormat.map { ["--object-format=" + $0] } ?? []))
        return directory
    }

    private func lfsRepository(customStorage: Bool = false, objectFormat: String? = nil) throws -> URL {
        guard GitCommandExecution.run(["lfs", "version"],
                                      in: FileManager.default.temporaryDirectory.path).status == 0 else {
            throw XCTSkip("Real Git LFS is unavailable on this test machine")
        }
        let root = try repository(objectFormat: objectFormat)
        // The isolated repository disables hooks. LFS installs its own hooks
        // locally, after which the fixture restores hook isolation.
        _ = try git(["config", "--local", "core.hooksPath", ".git/hooks"], in: root)
        _ = try git(["lfs", "install", "--local"], in: root)
        _ = try git(["config", "--local", "core.hooksPath", "/dev/null"], in: root)
        if customStorage {
            _ = try git(["config", "--local", "lfs.storage",
                         root.appendingPathComponent(".git/custom-lfs-storage").path], in: root)
        }
        _ = try git(["lfs", "track", "*.csv"], in: root)
        return root
    }

    private func lfsMedia(path: String, revision: String, in root: URL) throws -> URL {
        let pointer = try git(["show", "\(revision):\(path)"], in: root)
        let environment = try git(["lfs", "env"], in: root)
        guard let object = pointer.components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("oid sha256:") }),
              let directory = environment.components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("LocalMediaDir=") }) else {
            throw WorkspaceError.notFound
        }
        let sha = String(object.dropFirst("oid sha256:".count))
        let path = String(directory.dropFirst("LocalMediaDir=".count))
        let media = URL(fileURLWithPath: path).appendingPathComponent(
            "\(sha.prefix(2))/\(sha.dropFirst(2).prefix(2))/\(sha)"
        ).standardizedFileURL
        guard media.path.hasPrefix(root.standardizedFileURL.path + "/") else {
            throw WorkspaceError.notFound
        }
        return media
    }

    private func cachedLFSObjectNames(in root: URL) -> Set<String> {
        let objects = root.appendingPathComponent(".git/lfs/objects")
        let enumerator = FileManager.default.enumerator(at: objects,
                                                       includingPropertiesForKeys: [.isRegularFileKey])
        return Set((enumerator?.allObjects as? [URL] ?? []).map(\.lastPathComponent)
            .filter { $0.utf8.count == 64 })
    }

    @discardableResult
    private func git(_ args: [String], in root: URL) throws -> String {
        let result = GitCommandExecution.run(args, in: root.path, timeout: 20)
        guard result.status == 0 else {
            XCTFail(result.stderr)
            throw WorkspaceError.notFound
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw WorkspaceError.timedOut }
            try await Task.sleep(for: .milliseconds(18))
        }
    }

    private func requireVersionFile(
        _ diff: DiffTab, before: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> FileTab {
        await diff.prepareVersionPreview(before: before)
        switch diff.presentedVersionPreview(before: before) {
        case .file(let preview): return preview
        case .missing: XCTFail("Version was unexpectedly absent", file: file, line: line)
        case .failed(let message): XCTFail(message, file: file, line: line)
        case nil: XCTFail("Version was not published", file: file, line: line)
        }
        throw WorkspaceError.notFound
    }

    func testMixedFormatVersionPreviewAndZoomFollowTheRenderedSide() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "# Before\n\nPlain text with a stable source.\n"
        try Data(original.utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "before"], in: root)
        let base = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", "note.txt", "note.md"], in: root)
        _ = try git(["commit", "-qm", "rename"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openCommitDiff(repoRoot: root.path, path: "note.md", commitHash: head,
                               parentHash: base, status: "R", origPath: "note.txt")
        guard case .diff(let diff)? = manager.selectedProject?.focusedContent else {
            return XCTFail("The historical comparison must be active")
        }
        try await wait { !diff.isLoading }
        diff.showsVersionPreview = true
        let before = try await requireVersionFile(diff, before: true)
        let after = try await requireVersionFile(diff)
        XCTAssertTrue(diff.focusedVersionFile === after)
        XCTAssertEqual(manager.focusedFontRole, .reader)
        XCTAssertTrue(diff.focusVersionFile(before, before: true))
        XCTAssertEqual(manager.focusedFontRole, .editor)
        XCTAssertTrue(manager.canFind)

        let host = NSHostingView(rootView: DiffVersionPreviewView(
            diff: diff, isFocused: false, canFocus: { true }, onFocused: {}))
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 800, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func source(in view: NSView) -> NativeCodeTextView? {
            if let editor = view as? NativeCodeTextView { return editor }
            return view.subviews.lazy.compactMap { source(in: $0) }.first
        }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return source(in: host) != nil
        }
        let editor = try XCTUnwrap(source(in: host))
        XCTAssertEqual(editor.string, original)
        XCTAssertFalse(editor.isEditable)
        XCTAssertTrue(editor.isSelectable)
        XCTAssertEqual(try git(["status", "--porcelain"], in: root), "")
    }

    func testVersionCommandsAndAssetRefreshFollowAcceptedRendererInRealPanel() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let note = root.appendingPathComponent("note.md")
        let asset = root.appendingPathComponent("badge.svg")
        let document = "# Saved version\n\n![badge](badge.svg)\n\nfind needle\n"
        let original = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"30\"><rect width=\"30\" height=\"30\" fill=\"red\"/></svg>".utf8)
        let changed = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"30\"><rect width=\"30\" height=\"30\" fill=\"green\"/></svg>".utf8)
        try Data(document.utf8).write(to: note)
        try original.write(to: asset)
        try git(["add", "."], in: root)
        try git(["commit", "-qm", "initial"], in: root)
        try Data((document + "\nChanged worktree\n").utf8).write(to: note)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openDiff(repoRoot: root.path, path: "note.md", staged: false,
                         untracked: false, origPath: nil)
        let tab = try XCTUnwrap(manager.selectedProject?.selectedTab)
        guard case .diff(let diff) = tab.content else { return XCTFail("Expected DiffTab") }
        diff.showsVersionPreview = true
        try await wait { !diff.isLoading }
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 820, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: PanelContentView(
            tab: tab, isFocused: false, canFocus: { true }, onFocused: {},
            onNewBrowserTab: { _ in }, onNewFileTab: { _ in },
            presentationWindow: { [weak window] in window }, resourceDirectory: root.path))
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        func rendered(_ before: Bool) -> FileTab? {
            if case .file(let file)? = diff.presentedVersionPreview(before: before) { return file }
            return nil
        }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return rendered(false)?.markdownFind?.window === window
                && rendered(true)?.markdownFind?.window === window
        }
        let saved = try XCTUnwrap(rendered(false))
        let baseline = try XCTUnwrap(rendered(true))
        XCTAssertTrue(diff.focusedVersionFile === saved, "The visible after renderer is the default command target")
        XCTAssertEqual(manager.focusedFontRole, .reader)
        XCTAssertTrue(manager.canFind)
        let savedRevision = saved.previewAssetRevision
        let baselineRevision = baseline.previewAssetRevision
        let unrelated = NSWindow()
        unrelated.isReleasedWhenClosed = false
        defer { unrelated.close() }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: unrelated)
        XCTAssertEqual(saved.previewAssetRevision, savedRevision)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertGreaterThan(saved.previewAssetRevision, savedRevision)
        XCTAssertEqual(baseline.previewAssetRevision, baselineRevision)
        let beforeGitAction = saved.previewAssetRevision
        try changed.write(to: asset, options: .atomic)
        workspaceApplication.reloadAfterGitAction(repository: root.path, scope: "local",
                                                  affectedPaths: [asset.path])
        XCTAssertGreaterThan(saved.previewAssetRevision, beforeGitAction,
                             "A Git action on a dependency must refresh the mounted worktree preview")
        XCTAssertEqual(baseline.previewAssetRevision, baselineRevision)
        XCTAssertTrue(rendered(false) === saved)
        let url = try XCTUnwrap(URL(string: "badge.svg"))
        let savedAsset = try await saved.previewResource(in: nil).read(url, maxBytes: 4096)
        let baselineAsset = try await baseline.previewResource(in: nil).read(url, maxBytes: 4096)
        XCTAssertEqual(savedAsset, changed)
        XCTAssertEqual(baselineAsset, original)
        XCTAssertEqual(try Data(contentsOf: note), Data((document + "\nChanged worktree\n").utf8))

        try git(["add", "note.md"], in: root)
        manager.openDiff(repoRoot: root.path, path: "note.md", staged: true,
                         untracked: false, origPath: nil)
        guard case .diff(let staged)? = manager.selectedProject?.focusedContent else {
            return XCTFail("Expected staged DiffTab")
        }
        staged.showsVersionPreview = true
        try await wait { !staged.isLoading }
        await staged.prepareVersionPreview(before: false)
        guard case .file(let indexed)? = staged.presentedVersionPreview(before: false) else {
            return XCTFail("Expected staged renderer")
        }
        let indexedAsset = try await indexed.previewResource(in: nil).read(url, maxBytes: 4096)
        XCTAssertEqual(indexedAsset, original)
        try git(["add", "badge.svg"], in: root)
        let generation = staged.versionPreviewRevision
        workspaceApplication.reloadAfterGitAction(repository: root.path, scope: "local",
                                                  affectedPaths: [asset.path], indexOnly: true)
        XCTAssertGreaterThan(staged.versionPreviewRevision, generation,
                             "Index-only Git actions must invalidate dependent staged previews")
        await staged.prepareVersionPreview(before: false)
        guard case .file(let updated)? = staged.presentedVersionPreview(before: false) else {
            return XCTFail("Expected refreshed staged renderer")
        }
        let newIndexedAsset = try await updated.previewResource(in: nil).read(url, maxBytes: 4096)
        XCTAssertEqual(newIndexedAsset, changed)
    }

    func testImmutableVersionPreviewSurvivesRemountWithoutGitAndRetiresOnlyOnClose() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "# Before\n\n" + String(repeating: "Version source.\n", count: 80)
        try Data(original.utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "before"], in: root)
        let base = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", "note.txt", "note.md"], in: root)
        _ = try git(["commit", "-qm", "rename"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        let diff = DiffTab(repoRoot: root.path, path: "note.md",
                           source: .commit(hash: head, parent: base, status: "R"),
                           untracked: false, origPath: "note.txt", backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        defer { diff.retireContent() }
        try await wait { !diff.isLoading }
        diff.showsVersionPreview = true
        func presentation() -> AnyView {
            AnyView(DiffVersionPreviewView(diff: diff, isFocused: false, canFocus: { true }, onFocused: {}))
        }
        let host = NSHostingView(rootView: presentation())
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 800, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func source(in view: NSView) -> NativeCodeTextView? {
            if let editor = view as? NativeCodeTextView { return editor }
            return view.subviews.lazy.compactMap { source(in: $0) }.first
        }
        try await wait { host.layoutSubtreeIfNeeded(); return source(in: host) != nil }
        let editor = try XCTUnwrap(source(in: host))
        let selection = NSRange(location: 45, length: 7)
        editor.setSelectedRange(selection)
        XCTAssertEqual(editor.string, original)
        host.rootView = AnyView(EmptyView())
        try await wait { host.layoutSubtreeIfNeeded(); return editor.window == nil }
        let gitFolder = root.appendingPathComponent(".git")
        let suspended = root.appendingPathComponent(".git-suspended")
        try FileManager.default.moveItem(at: gitFolder, to: suspended)
        defer { try? FileManager.default.moveItem(at: suspended, to: gitFolder) }
        host.rootView = presentation()
        try await wait { host.layoutSubtreeIfNeeded(); return source(in: host) != nil }
        XCTAssertTrue(source(in: host) === editor, "A remount must retain the accepted native document")
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(editor.string, original)
        diff.retireContent()
        XCTAssertEqual(editor.string, "", "True tab closure must retire retained version content")
    }

    func testLiveVersionPreviewRetainsUnchangedRendererAndRefreshesChangedContentAndAssets() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let note = root.appendingPathComponent("note.md")
        let asset = root.appendingPathComponent("figure.png")
        let original = "# Before\n\n![figure](figure.png)\n"
        let changed = "# After\n\n![figure](figure.png)\n"
        try Data(original.utf8).write(to: note)
        try Data("old asset".utf8).write(to: asset)
        try git(["add", "."], in: root)
        try git(["commit", "-qm", "initial"], in: root)
        let working = DiffTab(repoRoot: root.path, path: "note.md", source: .worktree,
                              untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                              workspaceIdentity: nil)
        defer { working.retireContent() }
        try await wait { !working.isLoading }
        func prepared(_ tab: DiffTab, before: Bool) async throws -> FileTab {
            await tab.prepareVersionPreview(before: before)
            guard case .file(let file)? = tab.presentedVersionPreview(before: before) else {
                throw WorkspaceError.notFound
            }
            return file
        }
        let baseline = try await prepared(working, before: true)
        let saved = try await prepared(working, before: false)
        XCTAssertTrue(working.focusVersionFile(saved, before: false))
        working.reload()
        try await wait { !working.isLoading }
        let unchangedBaseline = try await prepared(working, before: true)
        let unchangedSaved = try await prepared(working, before: false)
        XCTAssertTrue(unchangedBaseline === baseline)
        XCTAssertTrue(unchangedSaved === saved)
        XCTAssertTrue(working.focusedVersionFile === saved)
        let revision = saved.previewAssetRevision
        try Data("new asset".utf8).write(to: asset)
        working.reload()
        try await wait { !working.isLoading }
        let assetRefresh = try await prepared(working, before: false)
        XCTAssertTrue(assetRefresh === saved)
        XCTAssertGreaterThan(saved.previewAssetRevision, revision)
        let url = try XCTUnwrap(URL(string: "figure.png"))
        let refreshed = try await assetRefresh.previewResource(in: nil).read(url, maxBytes: 100)
        XCTAssertEqual(refreshed, Data("new asset".utf8))
        try Data(changed.utf8).write(to: note)
        working.reload()
        try await wait { !working.isLoading }
        let replacement = try await prepared(working, before: false)
        XCTAssertFalse(replacement === saved)
        XCTAssertEqual(replacement.text, changed)
        XCTAssertTrue(working.focusedVersionFile === replacement)
        XCTAssertEqual(saved.text, "")
        XCTAssertFalse(working.focusVersionFile(saved, before: false), "An obsolete view cannot retarget commands")
        XCTAssertTrue(working.focusedVersionFile === replacement)
        let retainedBaseline = try await prepared(working, before: true)
        XCTAssertTrue(retainedBaseline === baseline)
        let staged = DiffTab(repoRoot: root.path, path: "note.md", source: .staged,
                             untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                             workspaceIdentity: nil)
        defer { staged.retireContent() }
        try await wait { !staged.isLoading }
        let pinned = try await prepared(staged, before: false)
        try git(["add", "figure.png"], in: root)
        staged.reload()
        try await wait { !staged.isLoading }
        let newPinned = try await prepared(staged, before: false)
        XCTAssertFalse(newPinned === pinned, "Changed pinned dependencies must invalidate the renderer")
        XCTAssertEqual(newPinned.text, original)
        let newAsset = try await newPinned.previewResource(in: nil).read(url, maxBytes: 100)
        XCTAssertEqual(newAsset, Data("new asset".utf8))
        staged.reload()
        try await wait { !staged.isLoading }
        let unchangedPinned = try await prepared(staged, before: false)
        XCTAssertTrue(unchangedPinned === newPinned)
    }

    func testGitPreviewLinksFollowTheRenderedVersionRatherThanTheWorkingFile() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appendingPathComponent("docs")
        let sub = docs.appendingPathComponent("features")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let originPath = "docs/features/browser.md"
        let guidePath = "docs/ui.md"
        let link = "[悬停目标提示](../ui.md#正文空间)"
        func write(_ marker: String) throws {
            try Data(("# " + marker + "\n\n" + link + "\n").utf8).write(to: root.appendingPathComponent(originPath))
            try Data(("# " + marker + "\n\n## 正文空间\n\n" + marker + " destination\n").utf8)
                .write(to: root.appendingPathComponent(guidePath))
        }
        try write("committed")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("alias.md").path,
                                                   withDestinationPath: guidePath)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "initial"], in: root)
        try write("indexed")
        _ = try git(["add", "-A"], in: root)
        try write("working")
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openDiff(repoRoot: root.path, path: originPath, staged: true, untracked: false, origPath: nil)
        let source = try XCTUnwrap(project.focusedTab)
        guard case .diff(let diff) = source.content else { return XCTFail("Expected diff") }
        diff.showsVersionPreview = true
        try await wait { !diff.isLoading }
        let before = try await requireVersionFile(diff, before: true)
        let after = try await requireVersionFile(diff)
        let group = try XCTUnwrap(project.dock.activeGroupID)
        // Preserve the accepted index even if another process changes it while reading.
        try write("later")
        _ = try git(["add", "-A"], in: root)
        try write("new working")
        let url = try XCTUnwrap(MarkdownNavigation.documentURL("../ui.md#正文空间"))
        for (file, marker) in [(before, "committed"), (after, "indexed")] {
            project.selectTab(source.id)
            let opened = await project.openMarkdownLink(.reader(url), from: file, origin: .tab(source.id),
                                                        in: group, isCurrent: { true })
            XCTAssertTrue(opened, marker)
            guard case .diff(let destination)? = project.focusedContent, destination !== diff else {
                return XCTFail("The link must open a distinct, read-only Git document")
            }
            let target = try await requireVersionFile(destination)
            XCTAssertEqual(destination.path, guidePath)
            XCTAssertTrue(target.text.contains(marker + " destination"))
            XCTAssertEqual(target.pendingMarkdownFragment, .link("正文空间"))
            XCTAssertFalse(target.canSaveWithEncoding)
            XCTAssertFalse(destination.isEditableNow)
        }
        project.selectTab(source.id)
        for raw in ["../../alias.md", "../../../outside.md", "../../missing.md"] {
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(raw))
            let opened = await project.openMarkdownLink(.reader(url), from: after, origin: .tab(source.id),
                                                        in: group, isCurrent: { true })
            XCTAssertFalse(opened, raw)
            XCTAssertTrue(project.focusedTab === source)
        }
        let beforeStatus = try git(["status", "--porcelain"], in: root)
        project.openFile(root.appendingPathComponent(guidePath).path)
        guard case .file(let live)? = project.focusedContent else { return XCTFail("Expected working document") }
        try await live.waitForText()
        XCTAssertTrue(live.text.contains("new working destination"))
        XCTAssertEqual(try git(["status", "--porcelain"], in: root), beforeStatus)
    }

    func testVersionPreviewPinsMarkdownAssetsToHistoryAndIndex() async throws {
        let root = try repository(objectFormat: "sha256")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let note = "docs/说明.md"
        let asset = root.appendingPathComponent("figure.png")
        func write(_ version: String) throws {
            try Data(("# " + version + "\n\n![image](../figure.png)\n").utf8)
                .write(to: root.appendingPathComponent(note))
            try Data(version.utf8).write(to: asset)
        }

        try write("commit")
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("alias.png").path, withDestinationPath: "figure.png")
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "initial"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        try write("staged")
        _ = try git(["add", "."], in: root)
        try write("working")

        let index = DiffTab(repoRoot: root.path, path: note, source: .staged, untracked: false,
                            origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let working = DiffTab(repoRoot: root.path, path: note, source: .worktree, untracked: false,
                              origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !index.isLoading && !working.isLoading }
        let prior = try await requireVersionFile(index, before: true)
        let staged = try await requireVersionFile(index)
        let saved = try await requireVersionFile(working)
        defer { index.retireContent(); working.retireContent() }
        XCTAssertTrue(prior.text.hasPrefix("# commit"))
        XCTAssertTrue(staged.text.hasPrefix("# staged"))
        XCTAssertTrue(saved.text.hasPrefix("# working"))
        XCTAssertFalse(saved.canSaveWithEncoding)
        XCTAssertFalse(staged.canOpenDocumentExternally)
        XCTAssertEqual(index.newContent, staged.text, "The native Diff must still have its exact source")
        let url = try XCTUnwrap(URL(string: "../figure.png"))
        let savedImage = try await saved.previewResource(in: nil).read(url, maxBytes: 100)
        XCTAssertEqual(savedImage, Data("working".utf8))

        _ = try git(["add", "figure.png"], in: root)
        _ = try git(["commit", "-qm", "later"], in: root)
        try write("new worktree")
        let priorImage = try await prior.previewResource(in: nil).read(url, maxBytes: 100)
        let stagedImage = try await staged.previewResource(in: nil).read(url, maxBytes: 100)
        XCTAssertEqual(priorImage, Data("commit".utf8))
        XCTAssertEqual(stagedImage, Data("staged".utf8))
        let rootRelative = try XCTUnwrap(URL(string: "/figure.png?raw=true"))
        let rootImage = try await staged.previewResource(in: nil).read(rootRelative, maxBytes: 100)
        XCTAssertEqual(rootImage, stagedImage)
        for preview in [prior, staged] {
            do {
                _ = try await preview.previewResource(in: nil).read(URL(string: "/alias.png")!, maxBytes: 100)
                XCTFail("Historical and staged preview must not follow a Git symlink")
            } catch WorkspaceError.notFound {}
        }
        do {
            _ = try await prior.previewResource(in: nil).read(URL(string: "../../outside.png")!, maxBytes: 100)
            XCTFail("A historic preview must not read an escaped path")
        } catch {}
        do {
            _ = try await prior.previewResource(in: nil).read(url, maxBytes: 2)
            XCTFail("Asset byte budget cannot be bypassed")
        } catch {}
        let historical = DiffTab(repoRoot: root.path, path: note, source: .revision(hash: revision),
                                untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !historical.isLoading }
        let raw = try await requireVersionFile(historical)
        defer { historical.retireContent() }
        XCTAssertEqual(raw.text, prior.text)
        let dirty = try git(["-c", "core.quotePath=false", "diff", "--name-only"], in: root)
        XCTAssertEqual(Set(dirty.split(separator: "\n").map(String.init)), [note, "figure.png"])
        XCTAssertTrue(try git(["diff", "--cached", "--name-only"], in: root).isEmpty)
    }

    func testVersionPreviewRendersBinaryImageAndReadOnlyTableAcrossChanges() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        func png(_ width: Int) throws -> Data {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for x in 0..<width { for y in 0..<2 { bitmap.setColor(.systemBlue, atX: x, y: y) } }
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let image = root.appendingPathComponent("old.png")
        let table = root.appendingPathComponent("table.csv")
        let svg = root.appendingPathComponent("graphic.svg")
        try png(2).write(to: image)
        let priorTable = "label,value\r\ncommitted,\"第一行\r\n第二行\"\r\n"
        try Data(priorTable.utf8).write(to: table)
        try Data("<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='10' height='10' fill='blue'/></svg>".utf8)
            .write(to: svg)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "before"], in: root)
        let base = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", "old.png", "new.png"], in: root)
        try png(5).write(to: root.appendingPathComponent("new.png"))
        _ = try git(["add", "new.png"], in: root)
        _ = try git(["rm", "graphic.svg"], in: root)
        _ = try git(["commit", "-qm", "after"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)

        func diff(_ path: String, _ source: DiffTab.Source, old: String? = nil) -> DiffTab {
            DiffTab(repoRoot: root.path, path: path, source: source, untracked: false,
                    origPath: old, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        }
        let imageDiff = diff("new.png", .commit(hash: head, parent: base, status: "R"), old: "old.png")
        let deleted = diff("graphic.svg", .commit(hash: head, parent: base, status: "D"))
        try await wait { !imageDiff.isLoading && !deleted.isLoading }
        let old = try await requireVersionFile(imageDiff, before: true)
        let new = try await requireVersionFile(imageDiff)
        guard case .image(let a) = old.content, case .image(let b) = new.content else {
            return XCTFail("Both Git blobs must reach the original image decoder")
        }
        XCTAssertEqual(a.pixelSize.width, 2)
        XCTAssertEqual(b.pixelSize.width, 5)
        XCTAssertFalse(old.canAnnotateImage || new.canAnnotateImage)
        defer { imageDiff.retireContent(); deleted.retireContent() }
        await deleted.prepareVersionPreview(before: false)
        guard case .missing? = deleted.presentedVersionPreview(before: false) else {
            return XCTFail("A deletion is absent, not an empty preview")
        }
        let artwork = try await requireVersionFile(deleted, before: true)
        XCTAssertTrue(deleted.focusedVersionFile === artwork, "Deleted files target the surviving side")
        await artwork.showSVGPreview(request: artwork.textPreviewRequestID)
        XCTAssertNotNil(artwork.svgPreview?.drawing)

        let csv = diff("table.csv", .revision(hash: base))
        try await wait { !csv.isLoading }
        let grid = try await requireVersionFile(csv)
        let snapshot = try await grid.delimitedSnapshot()
        let accepted = try XCTUnwrap(snapshot)
        XCTAssertEqual(Data(grid.text.utf8), Data(priorTable.utf8))
        XCTAssertFalse(grid.canEditDelimited(accepted))

        let host = NSHostingView(rootView: FileViewerView(file: grid, rendersOnlyPreview: true))
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 520, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { csv.retireContent(); window.close() }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return grid.delimitedTable.grid?.table.numberOfRows == 1
        }
        let native = try XCTUnwrap(grid.delimitedTable.grid)
        XCTAssertEqual(native.table.rect(ofRow: 0).height, native.table.rowHeight)
        native.table.onEdit(.init(row: 0, column: 1))
        let inspector = try XCTUnwrap(native.activeEditor)
        XCTAssertFalse(inspector.isEditable)
        XCTAssertTrue(inspector.isSelectable)
        XCTAssertEqual(inspector.string, "第一行\r\n第二行")
        XCTAssertEqual(try Data(contentsOf: table), Data(priorTable.utf8))
        XCTAssertTrue(try git(["status", "--porcelain"], in: root).isEmpty)
    }

    func testTinyLFSAnimationReadsFramesFromEachVersion() async throws {
        let root = try lfsRepository(customStorage: true, objectFormat: "sha256")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try git(["lfs", "track", "*.gif"], in: root)
        let image = root.appendingPathComponent("tiny.gif")
        // Two real 1×1 frames: the payload is smaller than its Git LFS pointer.
        let bytes = try XCTUnwrap(Data(base64Encoded:
            "R0lGODlhAQABAIAAAAAAAP///yH5BAAKAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7"))
        try bytes.write(to: image)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "tiny LFS gif"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        let pointer = try git(["show", "HEAD:tiny.gif"], in: root)
        XCTAssertTrue(pointer.hasPrefix("version https://git-lfs.github.com/spec/v1"))
        XCTAssertGreaterThan(pointer.utf8.count, bytes.count)
        // Exercise the saved-worktree pointer as well, without invoking a smudge filter.
        try Data((pointer + "\n").utf8).write(to: image)

        for source: DiffTab.Source in [.revision(hash: head), .staged, .worktree] {
            let diff = DiffTab(repoRoot: root.path, path: "tiny.gif", source: source,
                               untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
            try await wait { !diff.isLoading }
            let preview = try await requireVersionFile(diff)
            defer { diff.retireContent() }
            let request = try XCTUnwrap(preview.gifFramesRequest())
            let frames = try await request()
            XCTAssertEqual(frames.count, 2)
            let first = try await frames.read(0)
            let last = try await frames.read(1)
            XCTAssertEqual(last.image.width, 1)
            let firstPixel = try XCTUnwrap(NSBitmapImageRep(cgImage: first.image).colorAt(x: 0, y: 0))
            let lastPixel = try XCTUnwrap(NSBitmapImageRep(cgImage: last.image).colorAt(x: 0, y: 0))
            XCTAssertNotEqual(firstPixel, lastPixel)
        }
        XCTAssertEqual(try Data(contentsOf: image), Data((pointer + "\n").utf8))
    }

    func testGitVersionPreviewUsesNativeOfficePDFAndAudioPolicies() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TestFixtures/Documents")
        let supported: [(String, ReadOnlyDocument.Kind)] = [
            ("document.docx", .word), ("deck.pptx", .slides),
            ("workbook.xlsx", .workbook), ("document.pdf", .pdf)
        ]
        for (name, _) in supported {
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent(name),
                                             to: root.appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent))
        }
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("PDF/document-action.pdf"),
                                         to: root.appendingPathComponent("unsafe.pdf"))
        var wave = Data("RIFF".utf8)
        func word(_ n: UInt16) { wave.append(UInt8(truncatingIfNeeded: n)); wave.append(UInt8(n >> 8)) }
        func dword(_ n: UInt32) { word(UInt16(truncatingIfNeeded: n)); word(UInt16(n >> 16)) }
        dword(36 + 1_600)
        wave.append(Data("WAVEfmt ".utf8)); dword(16); word(1); word(1)
        dword(8_000); dword(16_000); word(2); word(16)
        wave.append(Data("data".utf8)); dword(1_600); wave.append(Data(repeating: 0, count: 1_600))
        try wave.write(to: root.appendingPathComponent("sound.wav"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "binary documents"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        func revision(_ path: String) -> DiffTab {
            DiffTab(repoRoot: root.path, path: path, source: .revision(hash: head), untracked: false,
                    origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        }
        for (name, expected) in supported {
            let diff = revision(URL(fileURLWithPath: name).lastPathComponent)
            try await wait { !diff.isLoading }
            let preview = try await requireVersionFile(diff)
            defer { diff.retireContent() }
            guard case .document(let document) = preview.content else {
                XCTFail("The native document loader must recognize " + name)
                continue
            }
            XCTAssertEqual(document.kind, expected)
            XCTAssertFalse(preview.canOpenDocumentExternally)
            preview.prepareDocumentPreview()
            switch expected {
            case .word: XCTAssertNotNil(preview.wordPreview)
            case .slides: XCTAssertNotNil(preview.documentPreview)
            case .workbook: XCTAssertNotNil(preview.xlsxDataPreview)
            case .pdf: XCTAssertNotNil(preview.pdfPreview)
            }
        }
        let unsafe = revision("unsafe.pdf")
        try await wait { !unsafe.isLoading }
        let rejected = try await requireVersionFile(unsafe)
        defer { unsafe.retireContent() }
        guard case .unavailable = rejected.content else { return XCTFail("Active PDF content was not rejected") }

        let audio = revision("sound.wav")
        try await wait { !audio.isLoading }
        let playable = try await requireVersionFile(audio)
        defer { audio.retireContent() }
        guard case .media(let native) = playable.content else { return XCTFail("WAV must use native playback") }
        XCTAssertEqual(native.kind, .audio)
        XCTAssertNotNil(playable.mediaPlayer)
        XCTAssertNotEqual(native.asset.url.path, root.appendingPathComponent("sound.wav").path)
        XCTAssertTrue(try git(["status", "--porcelain"], in: root).isEmpty)
    }

    func testRevisionRemainsReadonlyWhenSharedPreferencesEnableEditing() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("history one\n".utf8).write(to: root.appendingPathComponent("note.txt"))
        try Data().write(to: root.appendingPathComponent("empty.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "first revision"], in: root)
        let selected = try git(["rev-parse", "HEAD"], in: root)
        try Data("history two\n".utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["commit", "-qam", "updated"], in: root)
        let defaults = UserDefaults(suiteName: "bailey-history-" + UUID().uuidString)!
        let preferences = DiffViewPreferences(defaults: defaults)
        let revision = DiffTab(repoRoot: root.path, path: "note.txt",
            source: .revision(hash: selected), untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil, preferences: preferences)
        let empty = DiffTab(repoRoot: root.path, path: "empty.txt",
            source: .revision(hash: selected), untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil, preferences: preferences)
        try await wait { !revision.isLoading && !empty.isLoading }
        XCTAssertNil(revision.error)
        XCTAssertEqual(revision.newContent, "history one\n")
        XCTAssertEqual(revision.oldContent, "")
        XCTAssertFalse(revision.isEditableNow)
        XCTAssertFalse(revision.isEditing)
        XCTAssertNil(empty.error)
        XCTAssertEqual(empty.newContent, "")
        XCTAssertFalse(revision.isEditableNow)
        XCTAssertFalse(empty.isEditableNow)
        XCTAssertEqual(revision.newContent, "history one\n")
        XCTAssertEqual(empty.newContent, "")
        // The cross-process readonly text surface and keyboard/AX behavior
        // belong to GitHistoryUITests, not a synthetic NSWindow in BaileyTests.
    }

    func testRevisionToWorktreeFollowsRenameAndRefreshesWithoutWritingHistoricalBlob() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("old bytes\n".utf8).write(to: root.appendingPathComponent("old.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "old"], in: root)
        let selected = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", "old.txt", "new.txt"], in: root)
        _ = try git(["commit", "-qm", "rename"], in: root)
        try Data("new bytes\n".utf8).write(to: root.appendingPathComponent("new.txt"))
        let diff = DiffTab(repoRoot: root.path, path: "old.txt",
            source: .revisionWorktree(hash: selected), untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !diff.isLoading }
        XCTAssertNil(diff.error)
        XCTAssertEqual(diff.oldContent, "old bytes\n")
        XCTAssertEqual(diff.newContent, "new bytes\n")
        XCTAssertEqual(diff.resolvedWorktreePath, "new.txt")
        XCTAssertFalse(diff.isEditableNow)
        try Data("edited again\n".utf8).write(to: root.appendingPathComponent("new.txt"))
        // Simulate selecting the tab in the same turn that starts a background
        // projection of the already accepted snapshot.
        diff.recomputeDisplay()
        diff.refreshWhenSelected()
        XCTAssertTrue(diff.isLoading, "Reselecting must start reading the current renamed path")
        try await wait {
            diff.newContent == "edited again\n"
                && diff.display?.computation.unified.text.contains("edited again") == true
        }
        XCTAssertNil(diff.error)
        XCTAssertEqual(diff.resolvedWorktreePath, "new.txt")
        XCTAssertFalse(diff.isEditableNow)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("edited again\n".utf8))
        XCTAssertEqual(try git(["show", selected + ":old.txt"], in: root), "old bytes")

        // An unsuccessful reselection must leave the last accepted review intact.
        let review = try XCTUnwrap(diff.display?.computation.unified.text)
        let gitFolder = root.appendingPathComponent(".git")
        let suspended = root.appendingPathComponent(".git-suspended")
        try FileManager.default.moveItem(at: gitFolder, to: suspended)
        defer { try? FileManager.default.moveItem(at: suspended, to: gitFolder) }
        diff.recomputeDisplay()
        diff.refreshWhenSelected()
        XCTAssertTrue(diff.isLoading)
        try await wait { !diff.isLoading }
        XCTAssertNotNil(diff.error)
        XCTAssertEqual(diff.display?.computation.unified.text, review)
        XCTAssertEqual(diff.resolvedWorktreePath, "new.txt")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("edited again\n".utf8))
    }

    func testHistoricalDeletedFileReplacedByDirectoryOpensEmptyDeletionDiff() async throws {
        for format in ["sha1", "sha256"] {
            let root = try repository(objectFormat: format)
            defer { try? FileManager.default.removeItem(at: root) }
            let oldText = "old history body\n"
            try Data(oldText.utf8).write(to: root.appendingPathComponent("reused"))
            _ = try git(["add", "-A"], in: root)
            _ = try git(["commit", "-qm", "old file"], in: root)
            let parent = try git(["rev-parse", "HEAD"], in: root)

            try FileManager.default.removeItem(at: root.appendingPathComponent("reused"))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("reused"), withIntermediateDirectories: true
            )
            let addedText = "new folder child\n"
            try Data(addedText.utf8).write(to: root.appendingPathComponent("reused/child.txt"))
            let worktree = DiffTab(
                repoRoot: root.path, path: "reused", source: .worktree,
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !worktree.isLoading }
            XCTAssertNil(worktree.error)
            XCTAssertEqual(worktree.oldContent, oldText)
            XCTAssertEqual(worktree.newContent, "")
            XCTAssertTrue(worktree.hasChanges)

            // A pathspec for "reused" also matches its descendants. Populate
            // enough staged children to exceed the 64 KiB metadata budget if
            // the Git query enumerates them instead of selecting only the file.
            for index in 0..<1_200 {
                try Data("leaf\n".utf8).write(
                    to: root.appendingPathComponent("reused/leaf-\(index).txt")
                )
            }
            let specialPath = "literal[中] name.csv"
            let specialText = "strain,stress\n0,1\n"
            try Data(specialText.utf8).write(to: root.appendingPathComponent(specialPath))
            _ = try git(["add", "-A"], in: root)
            let special = DiffTab(
                repoRoot: root.path, path: specialPath, source: .staged,
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !special.isLoading }
            XCTAssertNil(special.error)
            XCTAssertEqual(special.newContent, specialText)
            let staged = DiffTab(
                repoRoot: root.path, path: "reused", source: .staged,
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !staged.isLoading }
            XCTAssertNil(staged.error)
            XCTAssertEqual(staged.oldContent, oldText)
            XCTAssertEqual(staged.newContent, "")
            XCTAssertTrue(staged.hasChanges)

            _ = try git(["commit", "-qm", "file to directory"], in: root)
            let head = try git(["rev-parse", "HEAD"], in: root)

            let deleted = DiffTab(
                repoRoot: root.path, path: "reused",
                source: .commit(hash: head, parent: parent, status: "D"),
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            let directory = DiffTab(
                repoRoot: root.path, path: "reused", source: .revision(hash: head),
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            let added = DiffTab(
                repoRoot: root.path, path: "reused/child.txt",
                source: .commit(hash: head, parent: parent, status: "A"),
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !deleted.isLoading && !directory.isLoading && !added.isLoading }
            XCTAssertNil(deleted.error)
            XCTAssertEqual(deleted.oldContent, oldText)
            XCTAssertEqual(deleted.newContent, "")
            XCTAssertTrue(deleted.hasChanges)
            XCTAssertEqual(directory.error, String(
                localized: "Selected Git revision does not contain this file", table: "Git"
            ))
            XCTAssertNil(added.error)
            XCTAssertEqual(added.newContent, addedText)
            XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
            XCTAssertTrue(try git(["status", "--porcelain=v1"], in: root).isEmpty)
        }
    }

    func testHistoricalDirectoryReplacedByFileRetainsDeletedChild() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("reused"), withIntermediateDirectories: true
        )
        let childText = "old child\n"
        try Data(childText.utf8).write(
            to: root.appendingPathComponent("reused/child.txt")
        )
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "old directory"], in: root)
        let parent = try git(["rev-parse", "HEAD"], in: root)

        try FileManager.default.removeItem(at: root.appendingPathComponent("reused"))
        let newText = "replacement file\n"
        try Data(newText.utf8).write(to: root.appendingPathComponent("reused"))
        let worktree = DiffTab(
            repoRoot: root.path, path: "reused/child.txt", source: .worktree,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !worktree.isLoading }
        XCTAssertNil(worktree.error)
        XCTAssertEqual(worktree.oldContent, childText)
        XCTAssertEqual(worktree.newContent, "")
        _ = try git(["add", "-A"], in: root)
        let staged = DiffTab(
            repoRoot: root.path, path: "reused/child.txt", source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !staged.isLoading }
        XCTAssertNil(staged.error)
        XCTAssertEqual(staged.oldContent, childText)
        XCTAssertEqual(staged.newContent, "")

        _ = try git(["commit", "-qm", "directory to file"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        let deleted = DiffTab(
            repoRoot: root.path, path: "reused/child.txt",
            source: .commit(hash: head, parent: parent, status: "D"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let added = DiffTab(
            repoRoot: root.path, path: "reused",
            source: .commit(hash: head, parent: parent, status: "A"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !deleted.isLoading && !added.isLoading }
        XCTAssertNil(deleted.error)
        XCTAssertEqual(deleted.oldContent, childText)
        XCTAssertEqual(deleted.newContent, "")
        XCTAssertNil(added.error)
        XCTAssertEqual(added.newContent, newText)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
        XCTAssertTrue(try git(["status", "--porcelain=v1"], in: root).isEmpty)
    }

    func testFileHistoryFollowsRenameAndStopsAtCurrentFilesOwnAddition() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = LocalWorkspaceBackend.shared
        let old = "old [draft].txt"
        let moved = "moved 例\nname.txt"
        let source = root.appendingPathComponent(old)
        let destination = root.appendingPathComponent(moved)
        try Data("committed original\n".utf8).write(to: source)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "original addition"], in: root)
        let add = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", "--", old, moved], in: root)
        try Data("sibling-only bytes\n".utf8).write(to: root.appendingPathComponent("sibling.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "rename and sibling"], in: root)
        let rename = try git(["rev-parse", "HEAD"], in: root)
        try Data("untracked old spelling\n".utf8).write(to: source)
        let untracked = try await GitFileHistory.target(for: source.path, backend: backend)
        XCTAssertNil(untracked)
        _ = try git(["add", "--", old], in: root)
        _ = try git(["commit", "-qm", "replacement addition"], in: root)
        let replacement = try git(["rev-parse", "HEAD"], in: root)
        try Data("working bytes are not in history\n".utf8).write(to: destination)

        let movedTarget = try await GitFileHistory.target(for: destination.path, backend: backend)
        let subject = try XCTUnwrap(movedTarget)
        let first = try await GitFileHistory.page(for: subject, limit: 1, backend: backend)
        XCTAssertEqual(first.entries.map(\.id), [rename])
        XCTAssertTrue(first.hasMore)
        let full = try await GitFileHistory.page(for: subject, limit: 10, backend: backend)
        XCTAssertEqual(full.entries.map(\.id), [rename, add])
        XCTAssertEqual(full.entries.map(\.path), [moved, old])
        XCTAssertEqual(full.entries.map(\.status), ["R", "A"])
        XCTAssertEqual(full.entries.first?.originalPath, old)
        XCTAssertEqual(full.entries.first?.parent, add)
        XCTAssertEqual(full.entries.first?.author, "History")
        XCTAssertEqual(full.entries.first?.subject, "rename and sibling")
        XCTAssertFalse(full.hasMore)

        let newTarget = try await GitFileHistory.target(for: source.path, backend: backend)
        let onlyNew = try await GitFileHistory.page(for: XCTUnwrap(newTarget), limit: 10, backend: backend)
        XCTAssertEqual(onlyNew.entries.map(\.id), [replacement])
        XCTAssertFalse(onlyNew.hasMore)
        XCTAssertEqual(try Data(contentsOf: destination), Data("working bytes are not in history\n".utf8))
    }

    func testFileHistoryUsesFirstParentRenameAndKeepsTheOriginalHeadAcrossPages() async throws {
        let root = try repository(objectFormat: "sha256")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = LocalWorkspaceBackend.shared
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("initial\n".utf8).write(to: folder.appendingPathComponent("before.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "initial nested file"], in: root)
        let original = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["switch", "-qc", "feature"], in: root)
        _ = try git(["mv", "nested/before.txt", "nested/after.txt"], in: root)
        _ = try git(["commit", "-qm", "renamed on feature"], in: root)
        _ = try git(["switch", "-q", "main"], in: root)
        _ = try git(["commit", "--allow-empty", "-qm", "main first parent"], in: root)
        let mainParent = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["merge", "--no-ff", "feature", "-qm", "merge recorded rename"], in: root)
        let merge = try git(["rev-parse", "HEAD"], in: root)
        let file = folder.appendingPathComponent("after.txt")
        let opened = try await GitFileHistory.target(for: file.path, backend: backend)
        let subject = try XCTUnwrap(opened)
        XCTAssertEqual(subject.path, "nested/after.txt")
        let first = try await GitFileHistory.page(for: subject, limit: 1, backend: backend)
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.entries.first?.id, merge)
        XCTAssertEqual(first.entries.first?.parent, mainParent)
        XCTAssertEqual(first.entries.first?.originalPath, "nested/before.txt")

        try Data("after opening the sheet\n".utf8).write(to: file)
        _ = try git(["commit", "-qam", "new head"], in: root)
        let more = try await GitFileHistory.page(for: subject, limit: 10, backend: backend)
        XCTAssertEqual(more.entries.map(\.id), [merge, original])
        XCTAssertFalse(more.hasMore)
    }

    func testFileHistoryAnUnbornRepoNewIndexEntryAndStagedRename() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = LocalWorkspaceBackend.shared
        let file = root.appendingPathComponent("first.txt")
        try Data("initial bytes\n".utf8).write(to: file)
        _ = try git(["add", "."], in: root)
        let unborn = try await GitFileHistory.target(for: file.path, backend: backend)
        XCTAssertNil(unborn)
        _ = try git(["commit", "-qm", "initial revision"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", "first.txt", "staged.txt"], in: root)
        let staged = try await GitFileHistory.target(
            for: root.appendingPathComponent("staged.txt").path, backend: backend
        )
        let current = try await GitFileHistory.page(for: XCTUnwrap(staged), limit: 10, backend: backend)
        XCTAssertEqual(current.entries.map(\.id), [revision])
        XCTAssertEqual(current.entries.map(\.path), ["first.txt"])
        let added = root.appendingPathComponent("new.txt")
        try Data("new file\n".utf8).write(to: added)
        _ = try git(["add", "new.txt"], in: root)
        let neverCommitted = try await GitFileHistory.target(for: added.path, backend: backend)
        XCTAssertNil(neverCommitted)
    }

    func testOpeningHistoricalFileFollowsRenameRatherThanReusedPath() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "old [draft].txt"
        let moved = "moved 草稿.txt"
        let originalURL = root.appendingPathComponent(original)
        try Data("original\n".utf8).write(to: originalURL)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "initial"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)

        let unchanged = await GitHistoricalFileLocator.resolve(
            root: root.path, path: original, revision: revision,
            backend: LocalWorkspaceBackend.shared, forOpening: true
        )
        XCTAssertEqual(unchanged, .found(original))

        _ = try git(["mv", "--", original, moved], in: root)
        _ = try git(["commit", "-qm", "renamed"], in: root)
        try Data("a different file\n".utf8).write(to: originalURL)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "different file at old path"], in: root)
        let renamed = await GitHistoricalFileLocator.resolve(
            root: root.path, path: original, revision: revision,
            backend: LocalWorkspaceBackend.shared, forOpening: true
        )
        XCTAssertEqual(renamed, .found(moved))

        _ = try git(["mv", "--", original, "unrelated.txt"], in: root)
        _ = try git(["commit", "-qm", "move unrelated replacement"], in: root)
        try Data("another different file\n".utf8).write(to: originalURL)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "second reuse"], in: root)
        let renamedAfterSecondReuse = await GitHistoricalFileLocator.resolve(
            root: root.path, path: original, revision: revision,
            backend: LocalWorkspaceBackend.shared, forOpening: true
        )
        XCTAssertEqual(renamedAfterSecondReuse, .found(moved))

        _ = try git(["rm", "--", moved], in: root)
        let noLongerExists = await GitHistoricalFileLocator.resolve(
            root: root.path, path: original, revision: revision,
            backend: LocalWorkspaceBackend.shared, forOpening: true
        )
        XCTAssertEqual(noLongerExists, .missing)
    }

    func testHistoricalRenameAcrossCommittedAndStagedStepsResolvesFinalFile() async throws {
        for format in ["sha1", "sha256"] {
            let root = try repository(objectFormat: format)
            defer { try? FileManager.default.removeItem(at: root) }
            let original = "old 文件.csv"
            let middle = "mid\t草稿.csv"
            let current = "new\n最终.csv"
            let baseLines = (1...100).map {
                String(format: "common-line-%03d-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", $0)
            }
            let midLines = Array(baseLines.prefix(65)) + (66...100).map {
                String(format: "mid-change-%03d-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", $0)
            }
            let latestLines = (1...34).map {
                String(format: "new-change-%03d-cccccccccccccccccccccccccccccccccccc", $0)
            } + Array(midLines.dropFirst(34))
            func bytes(_ lines: [String]) -> Data {
                Data((lines.joined(separator: "\n") + "\n").utf8)
            }
            let originalBytes = bytes(baseLines)
            let currentBytes = bytes(latestLines)
            try originalBytes.write(to: root.appendingPathComponent(original))
            _ = try git(["add", "-A"], in: root)
            _ = try git(["commit", "-qm", "initial"], in: root)
            let revision = try git(["rev-parse", "HEAD"], in: root)

            _ = try git(["mv", original, middle], in: root)
            try bytes(midLines).write(to: root.appendingPathComponent(middle))
            _ = try git(["add", "-A"], in: root)
            _ = try git(["commit", "-qm", "committed rename"], in: root)
            let head = try git(["rev-parse", "HEAD"], in: root)
            _ = try git(["mv", middle, current], in: root)
            try currentBytes.write(to: root.appendingPathComponent(current))
            _ = try git(["add", "-A"], in: root)
            let index = try git(["rev-parse", ":" + current], in: root)

            // Each immutable step is a real Git rename, but their combined
            // similarity is too low for revision-to-index rename detection.
            XCTAssertTrue(try git(["diff", "--cached", revision, "--name-status",
                                   "--find-renames", "--diff-filter=R"], in: root).isEmpty)
            XCTAssertTrue(try git(["diff", revision, "HEAD", "--name-status",
                                   "--find-renames", "--diff-filter=R"], in: root).hasPrefix("R"))
            XCTAssertTrue(try git(["diff", "--cached", "HEAD", "--name-status",
                                   "--find-renames", "--diff-filter=R"], in: root).hasPrefix("R"))

            let located = await GitHistoricalFileLocator.resolve(
                root: root.path, path: original, revision: revision,
                backend: LocalWorkspaceBackend.shared
            )
            XCTAssertEqual(located, .found(current))
            let diff = DiffTab(repoRoot: root.path, path: original,
                source: .revisionWorktree(hash: revision), untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await wait { !diff.isLoading }
            XCTAssertNil(diff.error)
            XCTAssertEqual(diff.resolvedWorktreePath, current)
            XCTAssertEqual(diff.oldContent, String(decoding: originalBytes, as: UTF8.self))
            XCTAssertEqual(diff.newContent, String(decoding: currentBytes, as: UTF8.self))
            XCTAssertFalse(diff.isEditableNow)
            XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
            XCTAssertEqual(try git(["rev-parse", ":" + current], in: root), index)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(current)), currentBytes)
        }
    }

    func testLFSRevisionToRenamedWorktreeUsesRealMediaWithoutCacheWrites() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "old-曲线.csv"
        let renamed = "new-曲线.csv"
        let initial = "strain,stress\n0,20\n1,40\n"
        let modified = "strain,stress\n0,20\n1,65\n"
        try Data(initial.utf8).write(to: root.appendingPathComponent(original))
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "original LFS media"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", original, renamed], in: root)
        _ = try git(["commit", "-qm", "LFS file rename"], in: root)
        try Data(modified.utf8).write(to: root.appendingPathComponent(renamed))
        let before = cachedLFSObjectNames(in: root)
        let index = try git(["rev-parse", ":" + renamed], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        let comparison = DiffTab(
            repoRoot: root.path, path: original, source: .revisionWorktree(hash: revision),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !comparison.isLoading && comparison.display != nil }
        XCTAssertNil(comparison.error)
        XCTAssertEqual(comparison.oldContent, initial)
        XCTAssertEqual(comparison.newContent, modified)
        XCTAssertEqual(comparison.resolvedWorktreePath, renamed)
        XCTAssertFalse(comparison.isEditableNow)
        XCTAssertEqual(cachedLFSObjectNames(in: root), before,
                       "Navigating a historical LFS rename must not create new LFS media")
        XCTAssertEqual(try git(["rev-parse", ":" + renamed], in: root), index)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(renamed)),
                       Data(modified.utf8))

        // A staged rewrite may make the old->Index similarity too low.
        // The unchanged HEAD rename must still resolve the real working file.
        let rewritten = "completely,different\n1,123456\n2,222222\n3,999999\n"
        try Data(rewritten.utf8).write(to: root.appendingPathComponent(renamed))
        _ = try git(["add", "--", renamed], in: root)
        let lostInIndex = try git(
            ["diff", "--cached", "--name-status", "--find-renames",
             "--diff-filter=R", revision, "--"], in: root
        )
        XCTAssertEqual(lostInIndex, "", "The fixture must defeat direct index rename matching")
        let inHEAD = try git(
            ["diff", "--name-status", "--find-renames", "--diff-filter=R",
             revision, "HEAD", "--"], in: root
        )
        XCTAssertTrue(inHEAD.hasPrefix("R100\t"))
        let stagedCache = cachedLFSObjectNames(in: root)
        let fallback = DiffTab(
            repoRoot: root.path, path: original, source: .revisionWorktree(hash: revision),
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil
        )
        try await wait { !fallback.isLoading && fallback.display != nil }
        XCTAssertNil(fallback.error)
        XCTAssertEqual(fallback.oldContent, initial)
        XCTAssertEqual(fallback.newContent, rewritten)
        XCTAssertEqual(fallback.resolvedWorktreePath, renamed)
        XCTAssertEqual(cachedLFSObjectNames(in: root), stagedCache)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(renamed)),
                       Data(rewritten.utf8))
    }

    func testLFSStagedRenameResolvesViaIndexWithoutWorktreeClean() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "prior.csv"
        let renamed = "renamed.csv"
        let body = "strain,stress\n0,0\n1,4\n"
        let modified = "strain,stress\n0,0\n1,9\n"
        try Data(body.utf8).write(to: root.appendingPathComponent(original))
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "staged rename initial"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["mv", original, renamed], in: root)
        let index = try git(["rev-parse", ":" + renamed], in: root)
        try Data(modified.utf8).write(to: root.appendingPathComponent(renamed))
        let before = cachedLFSObjectNames(in: root)
        let comparison = DiffTab(
            repoRoot: root.path, path: original,
            source: .revisionWorktree(hash: revision), untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !comparison.isLoading && comparison.display != nil }
        XCTAssertNil(comparison.error)
        XCTAssertEqual(comparison.oldContent, body)
        XCTAssertEqual(comparison.newContent, modified)
        XCTAssertEqual(comparison.resolvedWorktreePath, renamed)
        XCTAssertEqual(cachedLFSObjectNames(in: root), before)
        XCTAssertEqual(try git(["rev-parse", ":" + renamed], in: root), index)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), revision)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(renamed)),
                       Data(modified.utf8))
    }

    func testLFSStashHistoryShowsRealMediaWithoutWritingWorktree() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "sample.csv"
        let file = root.appendingPathComponent(path)
        let before = "strain,stress\n0,12\n1,22\n"
        let stashed = "strain,stress\n0,12\n1,82\n"
        try Data(before.utf8).write(to: file)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "LFS stash base"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        try Data(stashed.utf8).write(to: file)
        _ = try git(["stash", "push", "-m", "LFS media stash"], in: root)
        let stash = try git(["rev-parse", "stash@{0}"], in: root)
        XCTAssertEqual(try Data(contentsOf: file), Data(before.utf8))
        let media = cachedLFSObjectNames(in: root)
        let diff = DiffTab(
            repoRoot: root.path, path: path,
            source: .commit(hash: stash, parent: head, status: "M"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !diff.isLoading && diff.display != nil }
        XCTAssertNil(diff.error)
        XCTAssertEqual(diff.oldContent, before)
        XCTAssertEqual(diff.newContent, stashed)
        XCTAssertEqual(diff.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(diff.display?.computation.unified.rows.filter { $0.kind == .removed }.count, 1)
        XCTAssertEqual(cachedLFSObjectNames(in: root), media)
        XCTAssertEqual(try Data(contentsOf: file), Data(before.utf8))
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
    }

    func testHistoricalDiffPreviewKeepsGitActiveAndExplicitActivationStillWorks() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("history.txt")
        try Data("baseline\n".utf8).write(to: file)
        _ = try git(["add", "history.txt"], in: root)
        _ = try git(["commit", "-qm", "base"], in: root)
        let base = try git(["rev-parse", "HEAD"], in: root)
        try Data("updated\n".utf8).write(to: file)
        _ = try git(["commit", "-qam", "update"], in: root)
        let update = try git(["rev-parse", "HEAD"], in: root)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.dock.select(.git)
        let gitGroup = try XCTUnwrap(project.dock.group(containing: .git))
        let initialGroup = project.dock.activeGroupID

        func open(activating: Bool) {
            manager.openCommitDiff(
                repoRoot: root.path, path: "history.txt", commitHash: update,
                parentHash: base, status: "M", origPath: nil,
                activating: activating
            )
        }
        open(activating: false)
        XCTAssertEqual(project.dock.activeGroupID, initialGroup)
        guard case .diff(let diff)? = project.selectedTab?.content else {
            return XCTFail("Historical preview must create a DiffTab")
        }
        try await wait { diff.hasLoadedContent }
        XCTAssertEqual(diff.oldContent, "baseline\n")
        XCTAssertEqual(diff.newContent, "updated\n")
        XCTAssertEqual(diff.source, .commit(hash: update, parent: base, status: "M"))
        XCTAssertEqual(project.dock.activeGroupID, gitGroup.id)
        open(activating: false)
        XCTAssertEqual(project.tabs.count, 1, "Reopening identical history must reuse the Diff")
        guard case .diff(let same)? = project.selectedTab?.content else {
            return XCTFail("Expected reused DiffTab")
        }
        XCTAssertTrue(same === diff)
        XCTAssertEqual(project.dock.activeGroupID, gitGroup.id)
        open(activating: true)
        XCTAssertNotEqual(project.dock.activeGroupID, gitGroup.id,
                          "Explicit activation must focus the Diff's visible group")
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), update)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "updated\n")
    }

    func testReopeningLoadedImmutableRevisionDoesNotRepeatGitRead() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("immutable text\n".utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "first"], in: root)
        let hash = try git(["rev-parse", "HEAD"], in: root)
        let project = Project(customDirectory: root.path, layout: .init())
        project.openHistoricalDiff(
            repoRoot: root.path, path: "note.txt", source: .revision(hash: hash), origPath: nil
        )
        guard case .diff(let old)? = project.selectedTab?.content else {
            return XCTFail("Missing revision tab")
        }
        try await wait { !old.isLoading && old.newContent == "immutable text\n" }
        let gitFolder = root.appendingPathComponent(".git")
        let suspended = root.appendingPathComponent(".git-suspended")
        try FileManager.default.moveItem(at: gitFolder, to: suspended)
        defer { try? FileManager.default.moveItem(at: suspended, to: gitFolder) }
        project.openHistoricalDiff(
            repoRoot: root.path, path: "note.txt", source: .revision(hash: hash), origPath: nil
        )
        guard case .diff(let selected)? = project.selectedTab?.content else {
            return XCTFail("Missing reused revision tab")
        }
        XCTAssertTrue(selected === old)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(old.error, "Immutable content already loaded must not be requeried on another click")
        XCTAssertEqual(old.newContent, "immutable text\n")
    }

    func testUnmergedWorktreeUsesStageTwoAndPreservesConflictStatus() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("conflict.txt")
        try Data("base\n".utf8).write(to: file)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "base"], in: root)
        _ = try git(["checkout", "-qb", "other"], in: root)
        try Data("theirs\n".utf8).write(to: file)
        _ = try git(["commit", "-qam", "other"], in: root)
        _ = try git(["checkout", "-q", "main"], in: root)
        try Data("ours\n".utf8).write(to: file)
        _ = try git(["commit", "-qam", "ours"], in: root)
        let merge = GitCommandExecution.run(["merge", "other"], in: root.path)
        XCTAssertNotEqual(merge.status, 0)
        let conflict = DiffTab(
            repoRoot: root.path, path: "conflict.txt", source: .worktree,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !conflict.isLoading }
        XCTAssertNil(conflict.error)
        XCTAssertTrue(conflict.isUnmerged)
        XCTAssertEqual(conflict.oldContent, "ours\n")
        XCTAssertTrue(conflict.newContent.contains("<<<<<<<"))
    }

    func testUnbornIndexAndLiteralSpecialPathResolveCorrectBlobs() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "folder/odd\tline\nname:colon.txt"
        let directory = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(name)
        let first = "内容👋\r\n"
        try Data(first.utf8).write(to: file)
        _ = try git(["add", "--", name], in: root)
        let unborn = DiffTab(
            repoRoot: root.path, path: name, source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !unborn.isLoading }
        XCTAssertNil(unborn.error)
        XCTAssertEqual(unborn.oldContent, "")
        XCTAssertEqual(Data(unborn.newContent.utf8), Data(first.utf8))
        _ = try git(["commit", "-qm", "first"], in: root)
        let hash = try git(["rev-parse", "HEAD"], in: root)
        let historical = DiffTab(
            repoRoot: root.path, path: name, source: .revision(hash: hash),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !historical.isLoading }
        XCTAssertNil(historical.error)
        XCTAssertEqual(Data(historical.newContent.utf8), Data(first.utf8))
        let updated = "新的行🪨\r\n"
        try Data(updated.utf8).write(to: file)
        _ = try git(["add", "--", name], in: root)
        let staged = DiffTab(
            repoRoot: root.path, path: name, source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !staged.isLoading }
        XCTAssertNil(staged.error)
        XCTAssertEqual(Data(staged.oldContent.utf8), Data(first.utf8))
        XCTAssertEqual(Data(staged.newContent.utf8), Data(updated.utf8))
    }

    func testReadFailureDoesNotEraseAlreadyLoadedHistoricalText() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("historical text\n".utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "baseline"], in: root)
        let hash = try git(["rev-parse", "HEAD"], in: root)
        let tab = DiffTab(
            repoRoot: root.path, path: "note.txt",
            source: .revision(hash: hash), untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !tab.isLoading && tab.newContent == "historical text\n" }
        let gitFolder = root.appendingPathComponent(".git")
        let suspended = root.appendingPathComponent(".git-suspended")
        try FileManager.default.moveItem(at: gitFolder, to: suspended)
        defer { try? FileManager.default.moveItem(at: suspended, to: gitFolder) }
        tab.reload()
        try await wait { !tab.isLoading }
        XCTAssertNotNil(tab.error)
        XCTAssertEqual(tab.newContent, "historical text\n")
        XCTAssertEqual(tab.display?.computation.unified.text, nil,
                       "Plain revision uses its native text rather than a synthetic diff")
    }

    func testSHA256RepositoryResolvesImmutableBlobsForHistoryIndexAndWorktree() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-history-sha256-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try git(["init", "-q", "-b", "main", "--object-format=sha256"], in: root)
        _ = try git(["config", "user.name", "History"], in: root)
        _ = try git(["config", "user.email", "history@example.invalid"], in: root)
        _ = try git(["config", "commit.gpgsign", "false"], in: root)
        _ = try git(["config", "core.hooksPath", "/dev/null"], in: root)

        let path = "unicode-甲😀.txt"
        let file = root.appendingPathComponent(path)
        try Data("base\r\n".utf8).write(to: file)
        _ = try git(["add", path], in: root)
        _ = try git(["commit", "-qm", "base"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        XCTAssertEqual(revision.utf8.count, 64)

        try Data("staged\r\n".utf8).write(to: file)
        _ = try git(["add", path], in: root)
        try Data("worktree\r\n".utf8).write(to: file)
        let history = DiffTab(
            repoRoot: root.path, path: path, source: .revision(hash: revision),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let staged = DiffTab(
            repoRoot: root.path, path: path, source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let worktree = DiffTab(
            repoRoot: root.path, path: path, source: .worktree,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !history.isLoading && !staged.isLoading && !worktree.isLoading }
        for tab in [history, staged, worktree] {
            XCTAssertNil(tab.error, tab.error ?? "64-byte OID should be supported")
        }
        XCTAssertEqual(history.newContent, "base\r\n")
        XCTAssertEqual(staged.oldContent, "base\r\n")
        XCTAssertEqual(staged.newContent, "staged\r\n")
        XCTAssertEqual(worktree.oldContent, "staged\r\n")
        XCTAssertEqual(worktree.newContent, "worktree\r\n")
    }

    func testAuthorizedWindowsSSHLFSReadsVerifiedMediaAcrossGitSources() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Real Windows LFS requires an explicitly authorized SSH test host")
        }
        let socket = "/tmp/bailey-remote-lfs-" + UUID().uuidString + ".sock"
        let backend = SSHWorkspaceBackend(
            runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 60
        )
        let created = try await backend.run(
            argv: ["mktemp", "-d", "/tmp/bailey-remote-lfs-XXXXXX"],
            cwd: nil, env: nil, stdin: nil, timeout: 60
        )
        XCTAssertEqual(created.status, 0, String(decoding: created.stderr, as: UTF8.self))
        let root = String(decoding: created.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard root.range(of: #"^/tmp/bailey-remote-lfs-[A-Za-z0-9]{6}$"#,
                         options: .regularExpression).map({
                             $0.lowerBound == root.startIndex && $0.upperBound == root.endIndex
                         }) == true else {
            throw WorkspaceError.notFound
        }
        func cleanup() async {
            do { try await backend.delete(paths: [root]) }
            catch { XCTFail("Could not clean test-owned remote LFS repository: \(error)") }
            if FileManager.default.fileExists(atPath: socket) {
                do {
                    let closed = try await Task.detached {
                        try ProcessRemoteCommandRunner.launch(
                            sshPath: "/usr/bin/ssh",
                            arguments: ["-S", socket, "-O", "exit", host],
                            stdin: nil, timeout: 15
                        )
                    }.value
                    XCTAssertEqual(closed.status, 0)
                } catch { XCTFail("Could not close test-owned SSH master: \(error)") }
            }
        }
        func command(_ argv: [String]) async throws -> Data {
            let result = try await backend.run(
                argv: argv, cwd: root, env: nil, stdin: nil, timeout: 60
            )
            XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
            guard result.status == 0 else { throw WorkspaceError.notFound }
            return result.stdout
        }

        do {
            let setup = """
            set -eu
            git init -q -b main
            git config user.name 'Bailey Windows LFS'
            git config user.email fixture@invalid
            git config commit.gpgsign false
            git config core.hooksPath .git/hooks
            git config filter.lfs.clean 'git-lfs clean -- %f'
            git config filter.lfs.smudge 'git-lfs smudge -- %f'
            git config filter.lfs.process 'git-lfs filter-process'
            git config filter.lfs.required true
            git config lfs.storage "$(cygpath -w "$PWD/.git/custom-lfs")"
            """
            let prepared = try await backend.run(
                argv: ["sh", "-s"], cwd: root, env: nil,
                stdin: Data(setup.utf8), timeout: 60
            )
            XCTAssertEqual(prepared.status, 0, String(decoding: prepared.stderr, as: UTF8.self))
            guard prepared.status == 0 else { throw WorkspaceError.notFound }

            let path = "试验 curve.csv"
            let initial = "strain,stress\n0,12\n1,44\n"
            let stagedText = "strain,stress\n0,12\n1,55\n"
            let worktreeText = "strain,stress\n0,12\n1,66\n"
            try await backend.write(
                path: root + "/.gitattributes",
                data: Data("*.csv filter=lfs diff=lfs merge=lfs -text\n".utf8)
            )
            try await backend.write(path: root + "/" + path, data: Data(initial.utf8))
            _ = try await command(["git", "add", "-A"])
            _ = try await command(["git", "commit", "-qm", "LFS historical CSV"])
            let revision = String(decoding: try await command(
                ["git", "rev-parse", "HEAD"]), as: UTF8.self
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let pointer = String(decoding: try await command(
                ["git", "show", "HEAD:" + path]), as: UTF8.self
            )
            XCTAssertTrue(pointer.hasPrefix("version https://git-lfs.github.com/spec/v1\n"))
            XCTAssertFalse(pointer.contains("strain,stress"))
            let lfsEnv = String(decoding: try await command(
                ["git", "lfs", "env"]), as: UTF8.self
            )
            XCTAssertTrue(lfsEnv.contains("LocalMediaDir="))
            XCTAssertTrue(lfsEnv.contains("custom-lfs"))

            try await backend.write(path: root + "/" + path, data: Data(stagedText.utf8))
            _ = try await command(["git", "add", "--", path])
            let stagedOID = try await command(["git", "rev-parse", ":" + path])
            try await backend.write(path: root + "/" + path, data: Data(worktreeText.utf8))
            let cached = try await command(
                ["sh", "-c", "find .git/custom-lfs/objects -type f | sort"]
            )
            let tabs: [DiffTab] = [
                DiffTab(repoRoot: root, path: path, source: .revision(hash: revision),
                        untracked: false, origPath: nil, backend: backend, workspaceIdentity: nil),
                DiffTab(repoRoot: root, path: path, source: .staged,
                        untracked: false, origPath: nil, backend: backend, workspaceIdentity: nil),
                DiffTab(repoRoot: root, path: path, source: .worktree,
                        untracked: false, origPath: nil, backend: backend, workspaceIdentity: nil),
                DiffTab(repoRoot: root, path: path, source: .revisionWorktree(hash: revision),
                        untracked: false, origPath: nil, backend: backend, workspaceIdentity: nil),
            ]
            let deadline = Date().addingTimeInterval(180)
            while tabs.contains(where: \.isLoading) {
                guard Date() < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(75))
            }
            for tab in tabs { XCTAssertNil(tab.error, tab.error ?? "") }
            XCTAssertEqual(tabs[0].newContent, initial)
            XCTAssertEqual(tabs[1].oldContent, initial)
            XCTAssertEqual(tabs[1].newContent, stagedText)
            XCTAssertEqual(tabs[2].oldContent, stagedText)
            XCTAssertEqual(tabs[2].newContent, worktreeText)
            XCTAssertEqual(tabs[3].oldContent, initial)
            XCTAssertEqual(tabs[3].newContent, worktreeText)
            XCTAssertTrue(tabs[2].isEditableNow)
            XCTAssertFalse(tabs[0].isEditableNow)
            let cachedAfter = try await command(
                ["sh", "-c", "find .git/custom-lfs/objects -type f | sort"]
            )
            let fileAfter = try await backend.read(path: root + "/" + path, maxBytes: 4096)
            let indexedAfter = try await command(["git", "rev-parse", ":" + path])
            let headAfter = try await command(["git", "rev-parse", "HEAD"])
            XCTAssertEqual(cachedAfter, cached, "Diff must not create new LFS media")
            XCTAssertEqual(fileAfter, Data(worktreeText.utf8))
            XCTAssertEqual(indexedAfter, stagedOID)
            XCTAssertEqual(String(decoding: headAfter, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines), revision)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    func testLFSRevisionCommitAndStagedUseRealCachedContentAfterAttributesChange() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "fig/中 文.csv"
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let first = "strain,stress\n0,1\n1,5\n"
        let second = "strain,stress\n0,1\n1,9\n2,12\n"
        try Data(first.utf8).write(to: url)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "LFS initial CSV"], in: root)
        let initial = try git(["rev-parse", "HEAD"], in: root)
        let pointer = try git(["show", "\(initial):\(path)"], in: root)
        XCTAssertTrue(pointer.hasPrefix("version https://git-lfs.github.com/spec/v1\n"))
        XCTAssertFalse(pointer.contains("strain,stress"),
                       "Git must store an actual LFS pointer for the fixture")
        try Data(second.utf8).write(to: url)
        _ = try git(["add", path], in: root)

        let revision = DiffTab(
            repoRoot: root.path, path: path, source: .revision(hash: initial),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let staged = DiffTab(
            repoRoot: root.path, path: path, source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !revision.isLoading && !staged.isLoading }
        XCTAssertNil(revision.error)
        XCTAssertEqual(revision.newContent, first)
        XCTAssertNil(staged.error)
        XCTAssertEqual(staged.oldContent, first)
        XCTAssertEqual(staged.newContent, second)
        XCTAssertFalse(staged.isEditableNow)

        _ = try git(["rm", ".gitattributes"], in: root)
        _ = try git(["commit", "-qm", "remove current LFS attributes"], in: root)
        let updated = try git(["rev-parse", "HEAD"], in: root)
        let history = DiffTab(
            repoRoot: root.path, path: path,
            source: .commit(hash: updated, parent: initial, status: "M"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let historical = DiffTab(
            repoRoot: root.path, path: path, source: .revision(hash: initial),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !history.isLoading && !historical.isLoading }
        XCTAssertNil(history.error)
        XCTAssertNil(historical.error)
        XCTAssertEqual(history.oldContent, first)
        XCTAssertEqual(history.newContent, second)
        XCTAssertEqual(historical.newContent, first,
                       "A historical pointer must not depend on current .gitattributes")
        XCTAssertEqual(try Data(contentsOf: url), Data(second.utf8))
    }

    func testLFSCustomStorageAndSHA256RepositoryResolveSelectedHistoricalMedia() async throws {
        for format in ["sha1", "sha256"] {
            let root = try lfsRepository(customStorage: true, objectFormat: format)
            defer { try? FileManager.default.removeItem(at: root) }
            let path = "data with space/试验.csv"
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let body = "sample,pressure\n0,20\n1,42\n"
            try Data(body.utf8).write(to: url)
            _ = try git(["add", "-A"], in: root)
            _ = try git(["commit", "-qm", "custom LFS storage"], in: root)
            let revision = try git(["rev-parse", "HEAD"], in: root)
            XCTAssertEqual(revision.utf8.count, format == "sha256" ? 64 : 40)
            let media = try lfsMedia(path: path, revision: revision, in: root)
            XCTAssertTrue(FileManager.default.fileExists(atPath: media.path))
            XCTAssertTrue(media.path.contains("custom-lfs-storage"))
            let diff = DiffTab(
                repoRoot: root.path, path: path, source: .revision(hash: revision),
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !diff.isLoading }
            XCTAssertNil(diff.error)
            XCTAssertEqual(diff.newContent, body)
            XCTAssertTrue(try git(["status", "--porcelain=v1"], in: root).isEmpty)
        }
    }

    func testLFSUncachedOrDamagedMediaNeverFallsBackToPointer() async throws {
        for removed in [true, false] {
            let root = try lfsRepository()
            defer { try? FileManager.default.removeItem(at: root) }
            let path = "test.csv"
            let url = root.appendingPathComponent(path)
            let body = "one,two\n3,4\n"
            try Data(body.utf8).write(to: url)
            _ = try git(["add", "-A"], in: root)
            _ = try git(["commit", "-qm", "cached LFS media"], in: root)
            let revision = try git(["rev-parse", "HEAD"], in: root)
            let media = try lfsMedia(path: path, revision: revision, in: root)
            if removed {
                try FileManager.default.removeItem(at: media)
            } else {
                try Data("corrupted media\n".utf8).write(to: media)
            }
            let diff = DiffTab(
                repoRoot: root.path, path: path, source: .revision(hash: revision),
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !diff.isLoading }
            let issue = try XCTUnwrap(diff.error)
            XCTAssertTrue(issue.contains("Git LFS"), issue)
            XCTAssertFalse(diff.hasLoadedContent)
            XCTAssertFalse(diff.newContent.contains("version https://git-lfs"))
            XCTAssertEqual(FileManager.default.fileExists(atPath: media.path), !removed,
                           "Diff browsing must not download or regenerate local LFS media")
            XCTAssertEqual(try Data(contentsOf: url), Data(body.utf8))
        }
    }

    func testLFSEncodedMediaAndNewlinePathRoundTripOriginalBytes() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let unicodePath = "资料/图\n图.csv"
        let bomPath = "bom.csv"
        let unicode = "# coding: gbk\n页岩,峰值\n0,12\n"
        let gbk = try XCTUnwrap(TextFileEncoding.gbk.encoded(unicode))
        let bom = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded("force,value\n1,2\n"))
        let unicodeURL = root.appendingPathComponent(unicodePath)
        try FileManager.default.createDirectory(at: unicodeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try gbk.write(to: unicodeURL)
        try bom.write(to: root.appendingPathComponent(bomPath))
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "encoded LFS data"], in: root)
        let oid = try git(["rev-parse", "HEAD"], in: root)
        let decoded = [
            (unicodePath, unicode, "GBK (CP936)"),
            (bomPath, "force,value\n1,2\n", "UTF-8 BOM"),
        ]
        for (path, original, encoding) in decoded {
            let tab = DiffTab(
                repoRoot: root.path, path: path, source: .revision(hash: oid),
                untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
            )
            try await wait { !tab.isLoading }
            XCTAssertNil(tab.error)
            XCTAssertEqual(tab.newContent, original)
            XCTAssertEqual(tab.fileEncoding.name, encoding)
        }
        XCTAssertEqual(try Data(contentsOf: unicodeURL), gbk)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(bomPath)), bom)
    }

    func testLFSPointerSizeMismatchIsRejectedWithoutMutatingMedia() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "valid.csv"
        try Data("one,two\n1,2\n".utf8).write(to: root.appendingPathComponent(source))
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "cache valid media"], in: root)
        let before = try git(["rev-parse", "HEAD"], in: root)
        let media = try lfsMedia(path: source, revision: before, in: root)
        let trueBytes = try Data(contentsOf: media)
        let pointer = try git(["show", "\(before):\(source)"], in: root)
        let altered = pointer.replacingOccurrences(of: "size \(trueBytes.count)",
                                                    with: "size \(trueBytes.count + 1)") + "\n"
        XCTAssertNotEqual(altered, pointer)
        try Data(altered.utf8).write(to: root.appendingPathComponent("mismatch.txt"))
        _ = try git(["add", "mismatch.txt"], in: root)
        _ = try git(["commit", "-qm", "mismatch pointer metadata"], in: root)
        let commit = try git(["rev-parse", "HEAD"], in: root)
        let tab = DiffTab(
            repoRoot: root.path, path: "mismatch.txt", source: .revision(hash: commit),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !tab.isLoading }
        XCTAssertTrue(tab.error?.contains("SHA-256") ?? false)
        XCTAssertFalse(tab.hasLoadedContent)
        XCTAssertEqual(try Data(contentsOf: media), trueBytes)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), commit)
    }

    func testLFSActualMediaSizeBoundaryAndBinaryDecoding() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = 5 << 20
        let exactPath = "exact.csv"
        let largePath = "large.csv"
        let binaryPath = "binary.csv"
        try Data(repeating: 65, count: limit).write(to: root.appendingPathComponent(exactPath))
        try Data(repeating: 66, count: limit + 1).write(to: root.appendingPathComponent(largePath))
        try Data([0, 1, 2, 255]).write(to: root.appendingPathComponent(binaryPath))
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "LFS size and binary"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        let diffs = [exactPath, largePath, binaryPath].map { path in
            DiffTab(repoRoot: root.path, path: path, source: .revision(hash: revision),
                    untracked: false, origPath: nil,
                    backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        }
        try await wait { diffs.allSatisfy { !$0.isLoading } }
        XCTAssertNil(diffs[0].error)
        XCTAssertEqual(diffs[0].newContent.utf8.count, limit)
        XCTAssertNotNil(diffs[1].error)
        XCTAssertFalse(diffs[1].hasLoadedContent)
        XCTAssertNotNil(diffs[2].error)
        XCTAssertEqual(diffs[2].error, String(localized: "Binary file", table: "Git"))
        XCTAssertFalse(diffs[2].hasLoadedContent)
    }

    func testMalformedLFSPointerFailsExplicitlyWithoutExposingItsText() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let pointer = "version https://git-lfs.github.com/spec/v1\n"
            + "oid sha256:wrong\nsize 12\n"
        try Data(pointer.utf8).write(to: root.appendingPathComponent("raw.txt"))
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "malformed pointer"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        let diff = DiffTab(repoRoot: root.path, path: "raw.txt", source: .revision(hash: revision),
                           untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !diff.isLoading }
        XCTAssertEqual(diff.error, String(localized: "Invalid Git LFS pointer", table: "Git"))
        XCTAssertFalse(diff.hasLoadedContent)
        XCTAssertFalse(diff.newContent.contains("version https://git-lfs"))
    }

    func testLFSWorktreeAndRevisionCompareActualRowsWithoutCreatingNewMedia() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "strain.csv"
        let url = root.appendingPathComponent(path)
        let initial = "strain,stress\n0,0\n1,1\n2,4\n"
        let modified = "strain,stress\n0,0\n1,9\n2,4\n"
        let edited = "strain,stress\n0,0\n1,9\n2,16\n"
        try Data(initial.utf8).write(to: url)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "initial strain"], in: root)
        let initialRevision = try git(["rev-parse", "HEAD"] , in: root)
        let indexBefore = try git(["rev-parse", ":\(path)"], in: root)
        let mediaBefore = cachedLFSObjectNames(in: root)
        XCTAssertEqual(mediaBefore.count, 1)
        try Data(modified.utf8).write(to: url)

        let worktree = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                               untracked: false, origPath: nil,
                               backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let historical = DiffTab(repoRoot: root.path, path: path,
                                 source: .revisionWorktree(hash: initialRevision),
                                 untracked: false, origPath: nil,
                                 backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !worktree.isLoading && !historical.isLoading }
        XCTAssertNil(worktree.error)
        XCTAssertNil(historical.error)
        XCTAssertEqual(worktree.oldContent, initial)
        XCTAssertEqual(worktree.newContent, modified)
        XCTAssertEqual(historical.oldContent, initial)
        XCTAssertEqual(historical.newContent, modified)
        try await wait { worktree.display != nil && historical.display != nil }
        for tab in [worktree, historical] {
            XCTAssertEqual(tab.display?.computation.unified.rows.filter { $0.kind == .removed }.count, 1)
            XCTAssertEqual(tab.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        }
        XCTAssertEqual(cachedLFSObjectNames(in: root), mediaBefore,
                       "Reading Git LFS Diff must not run clean filters that create new objects")
        XCTAssertEqual(try git(["rev-parse", ":\(path)"], in: root), indexBefore)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), initialRevision)
        XCTAssertEqual(try Data(contentsOf: url), Data(modified.utf8))

        _ = try git(["add", "--", path], in: root)
        let stagedOID = try git(["rev-parse", ":\(path)"], in: root)
        let newMedia = cachedLFSObjectNames(in: root)
        XCTAssertNotEqual(stagedOID, indexBefore)
        try Data(edited.utf8).write(to: url)
        let unstaged = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                               untracked: false, origPath: nil,
                               backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !unstaged.isLoading }
        XCTAssertNil(unstaged.error)
        XCTAssertEqual(unstaged.oldContent, modified)
        XCTAssertEqual(unstaged.newContent, edited)
        try await wait { unstaged.display != nil }
        XCTAssertEqual(unstaged.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(unstaged.display?.computation.unified.rows.filter { $0.kind == .removed }.count, 1)
        XCTAssertEqual(cachedLFSObjectNames(in: root), newMedia)
        XCTAssertEqual(try git(["rev-parse", ":\(path)"], in: root), stagedOID)
        XCTAssertEqual(try Data(contentsOf: url), Data(edited.utf8))
    }

    func testActivatingLFSAfterPlainCommitDoesNotCreatePointerPatchOrMedia() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "transition.csv"
        let file = root.appendingPathComponent(path)
        let baseline = "name,stress\nA,10\nB,25\n"
        let edited = "name,stress\nA,10\nB,50\n"
        try FileManager.default.removeItem(at: root.appendingPathComponent(".gitattributes"))
        try Data(baseline.utf8).write(to: file)
        _ = try git(["add", "--", path], in: root)
        _ = try git(["commit", "-qm", "plain Git blob before LFS"], in: root)
        let plainOID = try git(["rev-parse", ":\(path)"], in: root)
        XCTAssertTrue(try git(["show", "HEAD:\(path)"], in: root).contains("name,stress"))
        _ = try git(["lfs", "track", "*.csv"], in: root)
        _ = try git(["add", ".gitattributes"], in: root)
        _ = try git(["commit", "-qm", "activate LFS for existing file"], in: root)
        let initialMedia = cachedLFSObjectNames(in: root)
        let unchanged = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                                untracked: false, origPath: nil,
                                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !unchanged.isLoading }
        XCTAssertNil(unchanged.error)
        XCTAssertEqual(unchanged.oldContent, baseline)
        XCTAssertEqual(unchanged.newContent, baseline)
        XCTAssertFalse(unchanged.hasChanges, "An LFS attribute transition must not invent content edits")
        XCTAssertEqual(cachedLFSObjectNames(in: root), initialMedia)

        try Data(edited.utf8).write(to: file)
        let updated = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                              untracked: false, origPath: nil,
                              backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !updated.isLoading }
        XCTAssertNil(updated.error)
        XCTAssertEqual(updated.oldContent, baseline)
        XCTAssertEqual(updated.newContent, edited)
        try await wait { updated.display != nil }
        XCTAssertEqual(updated.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(updated.display?.computation.unified.rows.filter { $0.kind == .removed }.count, 1)
        XCTAssertEqual(cachedLFSObjectNames(in: root), initialMedia,
                       "Read-only Diff must not create new LFS media through git hash-object")
        XCTAssertEqual(try git(["rev-parse", ":\(path)"], in: root), plainOID)
        XCTAssertEqual(try Data(contentsOf: file), Data(edited.utf8))
    }

    func testLFSPointerOnlyCheckoutIsNotEditableOrMisrepresentedAsCSV() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "placeholder.csv"
        let file = root.appendingPathComponent(path)
        let csv = "stress,value\n0,10\n1,20\n"
        try Data(csv.utf8).write(to: file)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "LFS fixture with media"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        let pointer = try git(["show", "\(revision):\(path)"], in: root) + "\n"
        XCTAssertTrue(pointer.hasPrefix("version https://git-lfs.github.com/spec/v1\n"))
        try Data(pointer.utf8).write(to: file)
        let files = [
            DiffTab(repoRoot: root.path, path: path, source: .worktree,
                    untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                    workspaceIdentity: nil),
            DiffTab(repoRoot: root.path, path: path,
                    source: .revisionWorktree(hash: revision),
                    untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                    workspaceIdentity: nil),
        ]
        try await wait { files.allSatisfy { !$0.isLoading } }
        for tab in files {
            XCTAssertEqual(tab.error, String(
                localized: "Git LFS worktree is still a pointer; restore its actual content before editing",
                table: "Git"
            ))
            XCTAssertFalse(tab.isEditableNow)
            XCTAssertFalse(tab.hasLoadedContent)
            XCTAssertFalse(tab.newContent.contains("version https://git-lfs"))
        }
        XCTAssertEqual(try Data(contentsOf: file), Data(pointer.utf8))
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), revision)
    }

    func testDisablingLFSAtributesAfterPointerCommitRetainsActualWorktreeDiff() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "after-attributes.csv"
        let file = root.appendingPathComponent(path)
        let baseline = "time,force\n0,20\n1,30\n"
        let modified = "time,force\n0,20\n1,60\n"
        try Data(baseline.utf8).write(to: file)
        _ = try git(["add", "-A"], in: root)
        _ = try git(["commit", "-qm", "LFS before attributes removed"], in: root)
        let original = try git(["rev-parse", "HEAD"], in: root)
        let pointer = try git(["show", "\(original):\(path)"], in: root)
        XCTAssertFalse(pointer.contains("time,force"))
        _ = try git(["rm", ".gitattributes"], in: root)
        _ = try git(["commit", "-qm", "remove LFS attributes"], in: root)
        let media = cachedLFSObjectNames(in: root)

        let clean = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                            untracked: false, origPath: nil,
                            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !clean.isLoading }
        XCTAssertNil(clean.error)
        XCTAssertEqual(clean.oldContent, baseline)
        XCTAssertEqual(clean.newContent, baseline)
        XCTAssertFalse(clean.hasChanges)
        try Data(modified.utf8).write(to: file)
        let changed = DiffTab(repoRoot: root.path, path: path,
                              source: .revisionWorktree(hash: original),
                              untracked: false, origPath: nil,
                              backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !changed.isLoading && changed.display != nil }
        XCTAssertNil(changed.error)
        XCTAssertEqual(changed.oldContent, baseline)
        XCTAssertEqual(changed.newContent, modified)
        XCTAssertEqual(changed.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(changed.display?.computation.unified.rows.filter { $0.kind == .removed }.count, 1)
        XCTAssertEqual(cachedLFSObjectNames(in: root), media)
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))
    }

    func testGitBlobAtExactFiveMiBIsReadableWhileNextByteIsRejected() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let cap = 5 << 20
        try Data(repeating: 65, count: cap).write(to: root.appendingPathComponent("exact.txt"))
        try Data(repeating: 66, count: cap + 1).write(to: root.appendingPathComponent("oversize.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "byte limit"], in: root)
        let hash = try git(["rev-parse", "HEAD"], in: root)
        let exact = DiffTab(
            repoRoot: root.path, path: "exact.txt", source: .revision(hash: hash),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let oversize = DiffTab(
            repoRoot: root.path, path: "oversize.txt", source: .revision(hash: hash),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !exact.isLoading && !oversize.isLoading }
        XCTAssertNil(exact.error)
        XCTAssertEqual(exact.newContent.utf8.count, cap)
        XCTAssertNotNil(oversize.error)
        XCTAssertFalse(oversize.hasLoadedContent)
    }

    func testInvalidRevisionIsNotMisreportedAsAFileMissingFromValidCommit() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("valid\n".utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "baseline"], in: root)
        let invalid = DiffTab(
            repoRoot: root.path, path: "note.txt",
            source: .revision(hash: "0000000000000000000000000000000000000001"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !invalid.isLoading }
        let failure = try XCTUnwrap(invalid.error)
        XCTAssertFalse(failure.contains("does not contain"), "An invalid Git object is not an absent path in a valid commit")
    }

    func testDanglingHeadRefIsNotMistakenForUnbornStagedDiff() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("baseline\n".utf8).write(to: root.appendingPathComponent("base.txt"))
        _ = try git(["add", "base.txt"], in: root)
        _ = try git(["commit", "-qm", "baseline"], in: root)
        try Data("staged\n".utf8).write(to: root.appendingPathComponent("new.txt"))
        _ = try git(["add", "new.txt"], in: root)

        // Both unborn and a dangling branch report HEAD^{commit} status 1.
        // Only the former has no refs/heads/main value at all.
        let branchRef = root.appendingPathComponent(".git/refs/heads/main")
        try Data((String(repeating: "1", count: 40) + "\n").utf8).write(to: branchRef)
        let tab = DiffTab(
            repoRoot: root.path, path: "new.txt", source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !tab.isLoading }
        XCTAssertNotNil(tab.error, "Broken HEAD must fail rather than turn the staged diff into an addition")
        XCTAssertFalse(tab.hasLoadedContent)
    }

    func testDeletedHistoricalDiffValidatesTheSelectedCommit() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("previous version\n".utf8).write(to: root.appendingPathComponent("removed.txt"))
        _ = try git(["add", "removed.txt"], in: root)
        _ = try git(["commit", "-qm", "baseline"], in: root)
        let parent = try git(["rev-parse", "HEAD"], in: root)
        _ = try git(["rm", "removed.txt"], in: root)
        _ = try git(["commit", "-qm", "remove"], in: root)
        let actual = try git(["rev-parse", "HEAD"], in: root)
        let valid = DiffTab(
            repoRoot: root.path, path: "removed.txt",
            source: .commit(hash: actual, parent: parent, status: "D"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        let invalid = DiffTab(
            repoRoot: root.path, path: "removed.txt",
            source: .commit(hash: String(repeating: "1", count: 40), parent: parent, status: "D"),
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil
        )
        try await wait { !valid.isLoading && !invalid.isLoading }
        XCTAssertNil(valid.error)
        XCTAssertEqual(valid.oldContent, "previous version\n")
        XCTAssertEqual(valid.newContent, "")
        XCTAssertNotNil(invalid.error, "A missing selected commit cannot be a successful file deletion")
        XCTAssertFalse(invalid.hasLoadedContent)
    }

    func testMissingSelectedRevisionReportsErrorButRootAndDeletedSidesMayBeEmpty() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("first\n".utf8).write(to: root.appendingPathComponent("note.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "first"], in: root)
        let first = try git(["rev-parse", "HEAD"], in: root)
        let missing = DiffTab(repoRoot: root.path, path: "not-in-commit.txt",
            source: .revision(hash: first), untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let rootAdded = DiffTab(repoRoot: root.path, path: "note.txt",
            source: .commit(hash: first, parent: nil, status: "A"), untracked: false,
            origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !missing.isLoading && !rootAdded.isLoading }
        XCTAssertNotNil(missing.error, "A failed selected revision is not an empty diff")
        XCTAssertEqual(rootAdded.oldContent, "")
        XCTAssertEqual(rootAdded.newContent, "first\n")
        XCTAssertNil(rootAdded.error)
        _ = try git(["rm", "note.txt"], in: root)
        _ = try git(["commit", "-qm", "deleted"], in: root)
        let removed = try git(["rev-parse", "HEAD"], in: root)
        let deletion = DiffTab(repoRoot: root.path, path: "note.txt",
            source: .commit(hash: removed, parent: first, status: "D"), untracked: false,
            origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await wait { !deletion.isLoading }
        XCTAssertEqual(deletion.oldContent, "first\n")
        XCTAssertEqual(deletion.newContent, "")
        XCTAssertNil(deletion.error)
    }

    func testResetHistoricalBinaryFileUpdatesIndexAndWorktreeWithoutChangingHead() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("binary file.bin")
        let historical = Data([0, 7, 255, 64, 12])
        try historical.write(to: path)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "binary historical"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        try Data([88, 77, 66]).write(to: path)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "binary new"], in: root)
        let currentHead = try git(["rev-parse", "HEAD"], in: root)
        try Data([22, 11]).write(to: path)
        _ = try git(["add", "."], in: root)
        try Data([33, 44]).write(to: path)

        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isBusy && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first(where: { $0.hash == revision }))
        model.loadHistoricalFiles(for: commit)
        try await wait { model.historicalFiles(for: commit) != nil }
        XCTAssertTrue(model.historicalFiles(for: commit)?.contains { $0.path == path.lastPathComponent } == true)
        let initialState = await model.historicalFileState(
            path.lastPathComponent, target: model.actionTarget())
        let state = try XCTUnwrap(initialState)
        model.resetHistoricalFile(path.lastPathComponent, at: commit,
                                  target: model.actionTarget(), expectedFileState: state)
        try await wait { !model.isBusy && model.operation != nil && model.operation?.finishedAt != nil }
        XCTAssertNil(model.lastError, model.lastError ?? "Failed to reset")
        XCTAssertEqual(try Data(contentsOf: path), historical)
        let staged = GitCommandExecution.runData(
            ["show", ":binary file.bin"], in: root.path, stdoutLimit: 128
        )
        XCTAssertEqual(staged.status, 0)
        XCTAssertEqual(staged.stdout, historical)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), currentHead)
    }

    func testResetHistoricalFileRefusesStaleWorkingBytesAfterConfirmation() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("target.txt")
        try Data("original\n".utf8).write(to: path)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "original"], in: root)
        let oldRevision = try git(["rev-parse", "HEAD"], in: root)
        try Data("new committed\n".utf8).write(to: path)
        _ = try git(["commit", "-qam", "changed"], in: root)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first { $0.hash == oldRevision })
        model.loadHistoricalFiles(for: commit)
        try await wait { model.historicalFiles(for: commit) != nil }
        let captured = await model.historicalFileState("target.txt", target: model.actionTarget())
        let state = try XCTUnwrap(captured)
        try Data("user changed after opening dialog\n".utf8).write(to: path)
        var prepared = false
        model.resetHistoricalFile("target.txt", at: commit,
                                  target: model.actionTarget(), expectedFileState: state,
                                  prepare: { prepared = true; return true })
        try await wait { !model.isBusy && model.operation?.finishedAt != nil }
        XCTAssertNotNil(model.lastError)
        XCTAssertFalse(prepared, "A stale confirmation must not even save pending editor text")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8),
                       "user changed after opening dialog\n")
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root),
                       try git(["rev-parse", "main"], in: root))
    }

    func testResetFileSavesDirtyTabThenOverwritesIndexDiskAndReloadsSameTab() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("note.txt")
        try Data("historical\n".utf8).write(to: path)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "original"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        try Data("current\n".utf8).write(to: path)
        _ = try git(["commit", "-qam", "updated"], in: root)
        let head = try git(["rev-parse", "HEAD"], in: root)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.openFile(path.path)
        guard case .file(let file) = project.selectedTab?.content else { return XCTFail("FileTab missing") }
        try await file.waitForText()
        let tabID = project.selectedTabID
        file.autoSaveSuspendedForClose = true
        file.appendText("unsaved\n")
        XCTAssertTrue(file.isDirty)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let target = model.actionTarget()
        let commit = try XCTUnwrap(model.recentCommits.first { $0.hash == revision })
        model.loadHistoricalFiles(for: commit)
        try await wait { model.historicalFiles(for: commit) != nil }
        let captured = await model.historicalFileState("note.txt", target: target)
        let state = try XCTUnwrap(captured)
        model.resetHistoricalFile("note.txt", at: commit, target: target, expectedFileState: state,
            prepare: { false })
        try await wait { !model.isBusy && model.operation?.finishedAt != nil }
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "current\nunsaved\n")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "current\n")
        model.resetHistoricalFile("note.txt", at: commit, target: target, expectedFileState: state,
            prepare: { await self.workspaceApplication.saveBeforeGitAction(repository: root.path, scope: "local", isCurrent: { true }) },
            isCurrentTarget: { self.workspaceApplication.canRunGitAction(repository: root.path, scope: "local") },
            completion: { success in
                if success { self.workspaceApplication.reloadAfterGitAction(repository: root.path, scope: "local") }
            })
        try await wait { !model.isBusy && model.operation?.finishedAt != nil }
        XCTAssertNil(model.lastError, model.lastError ?? "")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "historical\n")
        XCTAssertEqual(try git(["show", ":note.txt"], in: root), "historical")
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
        try await wait { file.text == "historical\n" }
        XCTAssertEqual(project.selectedTabID, tabID)
        XCTAssertFalse(file.isDirty)
    }

    func testResetFileRejectsIndexChangeDuringPreparation() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("note.txt")
        try Data("historical\n".utf8).write(to: path)
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "original"], in: root)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first)
        model.loadHistoricalFiles(for: commit)
        try await wait { model.historicalFiles(for: commit) != nil }
        let captured = await model.historicalFileState("note.txt", target: model.actionTarget())
        let state = try XCTUnwrap(captured)
        model.resetHistoricalFile("note.txt", at: commit, target: model.actionTarget(),
            expectedFileState: state, prepare: {
                do {
                    try Data("external staged update\n".utf8).write(to: path)
                    _ = try self.git(["add", "note.txt"], in: root)
                    return true
                } catch { return false }
            })
        try await wait { !model.isBusy && model.operation?.finishedAt != nil }
        XCTAssertNotNil(model.lastError)
        XCTAssertEqual(try git(["show", ":note.txt"], in: root), "external staged update")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "external staged update\n")
    }

    func testProjectRestoresDistinctNativeTabsForHistoricalDiffModes() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("revision\n".utf8).write(to: root.appendingPathComponent("file.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "original"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        try Data("new\n".utf8).write(to: root.appendingPathComponent("file.txt"))

        let project = Project(customDirectory: root.path, layout: .init())
        let source: [DiffTab.Source] = [
            .commit(hash: revision, parent: nil, status: "A"),
            .revision(hash: revision),
            .revisionWorktree(hash: revision),
        ]
        for kind in source {
            project.openHistoricalDiff(repoRoot: root.path, path: "file.txt",
                                       source: kind, origPath: nil)
        }
        XCTAssertEqual(project.tabs.count, 3)
        project.openHistoricalDiff(repoRoot: root.path, path: "file.txt",
                                   source: source[1], origPath: nil)
        XCTAssertEqual(project.tabs.count, 3, "Only identical source modes may reuse a tab")
        let snapshots: [SessionSnapshot.ProjectSnapshot.ContentSnapshot] = source.map { kind in
            .diff(repoRoot: root.path, path: "file.txt", source: kind,
                  untracked: false, origPath: nil)
        }
        let decoded = try JSONDecoder().decode(
            [SessionSnapshot.ProjectSnapshot.ContentSnapshot].self,
            from: JSONEncoder().encode(snapshots))
        let restored = Project(customDirectory: root.path, layout: .init())
        restored.restoreTabs(from: decoded.map { .init(content: $0) })
        XCTAssertEqual(restored.tabs.count, 3)
        for (tab, kind) in zip(restored.tabs, source) {
            guard case .diff(let diff) = tab.content else {
                XCTFail("Historical file restored as non-Diff content")
                continue
            }
            XCTAssertEqual(diff.source, kind)
            diff.refreshOnAppear()
            try await wait { diff.hasLoadedContent || diff.error != nil }
            XCTAssertNil(diff.error)
            XCTAssertTrue(diff.hasLoadedContent)
            XCTAssertFalse(diff.isEditableNow)
        }
    }

    func testRestoredDiffsReadTheirGitSourcesOnlyWhenDisplayed() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("restore.txt")
        let committed = "committed text\n"
        let staged = "staged text\n"
        let worktree = "worktree text\n"
        let refreshedWorktree = "worktree text after the Git action\n"
        try Data(committed.utf8).write(to: file)
        try git(["add", file.lastPathComponent], in: root)
        try git(["commit", "-qm", "original"], in: root)
        let revision = try git(["rev-parse", "HEAD"], in: root)
        try Data(staged.utf8).write(to: file)
        try git(["add", file.lastPathComponent], in: root)
        try Data(worktree.utf8).write(to: file)

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let sources: [DiffTab.Source] = [.worktree, .staged, .revision(hash: revision),
                                         .revision(hash: String(repeating: "0", count: revision.count))]
        let tabs = project.restoreTabs(from: sources.map { source in
            .init(content: .diff(repoRoot: root.path, path: file.lastPathComponent, source: source,
                                 untracked: false, origPath: nil))
        })
        let diffs = try tabs.map { tab in
            guard case .diff(let diff) = tab.content else { throw WorkspaceError.notFound }
            return diff
        }
        project.selectTab(try XCTUnwrap(tabs.first).id)
        for diff in diffs {
            XCTAssertFalse(diff.isLoading, "Restoring or restoring selection alone must not start a Git read")
            XCTAssertFalse(diff.hasLoadedContent)
            XCTAssertNil(diff.nativeSurface)
        }
        let other = root.appendingPathComponent("other.txt")
        try Data("other staged text\n".utf8).write(to: other)
        try git(["add", other.lastPathComponent], in: root)
        workspaceApplication.reloadAfterGitAction(repository: root.path, scope: "local", indexOnly: true)
        XCTAssertTrue(diffs.allSatisfy { !$0.isLoading && !$0.hasLoadedContent },
                      "Repository changes must not start unread restored Diff tabs")

        let window = NSWindow(contentRect: .init(x: -1000, y: -1000, width: 800, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        func display(_ diff: DiffTab) -> NSHostingView<DiffViewerView> {
            let host = NSHostingView(rootView: DiffViewerView(diff: diff))
            window.contentView = host
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            return host
        }
        for (index, text) in [worktree, staged, committed].enumerated() {
            project.selectTab(tabs[index].id)
            let diff = diffs[index]
            let host = display(diff)
            try await wait {
                host.layoutSubtreeIfNeeded()
                return diff.hasLoadedContent && !diff.isLoading && diff.nativeSurface?.window === window
            }
            XCTAssertNil(diff.error)
            XCTAssertEqual(diff.newContent, text)
            XCTAssertEqual(diff.isEditableNow, index == 0)
            if index == 0 {
                let surface = try XCTUnwrap(diff.nativeSurface)
                try Data(refreshedWorktree.utf8).write(to: file)
                workspaceApplication.reloadAfterGitAction(repository: root.path, scope: "local")
                try await wait { !diff.isLoading && diff.newContent == refreshedWorktree }
                XCTAssertTrue(diff.nativeSurface === surface)
            }
            for background in diffs.dropFirst(index + 1) {
                XCTAssertFalse(background.isLoading)
                XCTAssertFalse(background.hasLoadedContent, "Unshown tabs keep their description, not Git content")
                XCTAssertNil(background.error)
            }
        }

        let missing = try XCTUnwrap(diffs.last)
        project.selectTab(try XCTUnwrap(tabs.last).id)
        let host = display(missing)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return !missing.isLoading && missing.error != nil
        }
        XCTAssertFalse(missing.hasLoadedContent)
        XCTAssertNil(missing.nativeSurface)
        XCTAssertEqual(try Data(contentsOf: file), Data(refreshedWorktree.utf8))
    }

    func testExpandingCommitLoadsBinaryMetadataOnceAndPreservesGitRenamePaths() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([0, 1, 2, 3]).write(to: root.appendingPathComponent("original binary.bin"))
        try Data("normal text\n".utf8).write(to: root.appendingPathComponent("text.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "original"], in: root)
        let first = try git(["rev-parse", "HEAD"], in: root)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first { $0.hash == first })
        model.loadHistoricalChangeDetails(for: commit)
        try await wait { model.historicalChangeDetails[first] != nil }
        XCTAssertTrue(model.isHistoricalBinaryFile(commit: commit, path: "original binary.bin"))
        XCTAssertFalse(model.isHistoricalBinaryFile(commit: commit, path: "text.txt"))
        XCTAssertEqual(model.historicalChangeDetails[first]?.insertions, 1)
        XCTAssertEqual(model.historicalChangeDetails[first]?.deletions, 0)
        _ = try git(["mv", "original binary.bin", "renamed binary.bin"], in: root)
        _ = try git(["commit", "-qm", "renamed binary"], in: root)
        let second = try git(["rev-parse", "HEAD"], in: root)
        model.refresh()
        try await wait { !model.isRefreshing && model.recentCommits.first?.hash == second }
        let renamed = try XCTUnwrap(model.recentCommits.first)
        model.loadHistoricalChangeDetails(for: renamed)
        try await wait { model.historicalChangeDetails[second] != nil }
        XCTAssertTrue(model.isHistoricalBinaryFile(commit: renamed, path: "renamed binary.bin"))
        XCTAssertEqual(model.historicalChangeDetails[second]?.insertions, 0)
        XCTAssertEqual(model.historicalChangeDetails[second]?.deletions, 0)
    }

    func testSelectedBinaryAndLargeRevisionsExplainWhyTheyCannotRenderAsText() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([0, 1, 2, 3]).write(to: root.appendingPathComponent("binary.bin"))
        try Data(repeating: 66, count: (5 << 20) + 1).write(to: root.appendingPathComponent("large.txt"))
        _ = try git(["add", "."], in: root)
        _ = try git(["commit", "-qm", "binary and large"], in: root)
        let selected = try git(["rev-parse", "HEAD"], in: root)
        for (path, message) in [
            ("binary.bin", String(localized: "Binary file", table: "Git")),
            ("large.txt", String(localized: "File is too large to diff", table: "Git"))
        ] {
            let diff = DiffTab(repoRoot: root.path, path: path,
                source: .revision(hash: selected), untracked: false, origPath: nil,
                backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await wait { !diff.isLoading }
            XCTAssertEqual(diff.error, message,
                           "The native text view must not show invalid bytes as empty content: " + path)
        }
    }
}

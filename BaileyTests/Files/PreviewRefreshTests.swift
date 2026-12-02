import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Bailey

@MainActor
final class PreviewRefreshTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Bailey-PreviewRefresh-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func wait(line: UInt = #line, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the mounted preview to settle", line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testConcurrentHardLinkedPreviewAssetsKeepTheirAuthorizedNames() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let scoped = root.appending(path: "project")
        try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true)
        let links = (0..<16).map { scoped.appending(path: "asset-\($0).svg") }
        let bytes = Data(repeating: 0x41, count: 2 << 20)
        let first = try XCTUnwrap(links.first)
        try bytes.write(to: first)
        for alias in links.dropFirst() { try FileManager.default.linkItem(at: first, to: alias) }
        let expected = links.map { LocalPathScope.physicalPath($0.path) }
        let backend = LocalWorkspaceBackend.shared

        for _ in 0..<2 {
            try await withThrowingTaskGroup(of: Void.self) { jobs in
                for (index, alias) in links.enumerated() {
                    jobs.addTask {
                        let initial = try await backend.revalidatePreviewFile(
                            alias.path, maxBytes: bytes.count, confinedTo: scoped.path, previous: nil)
                        XCTAssertEqual(initial.data, bytes)
                        XCTAssertEqual(initial.file.path, expected[index])
                        let unchanged = try await backend.revalidatePreviewFile(
                            alias.path, maxBytes: bytes.count, confinedTo: scoped.path, previous: initial.file)
                        XCTAssertNil(unchanged.data)
                        XCTAssertEqual(unchanged.file.path, expected[index])
                    }
                }
                try await jobs.waitForAll()
            }
        }

        let initial = try await backend.revalidatePreviewFile(
            first.path, maxBytes: bytes.count, confinedTo: scoped.path, previous: nil)
        do {
            _ = try await backend.revalidatePreviewFile(
                first.path, maxBytes: bytes.count - 1, confinedTo: scoped.path, previous: initial.file)
            XCTFail("A smaller allowance cannot reuse an oversized file's cached version")
        } catch WorkspaceError.tooLarge {}
        let replacement = Data(repeating: 0x42, count: bytes.count)
        try replacement.write(to: first, options: .atomic)
        let changed = try await backend.revalidatePreviewFile(
            first.path, maxBytes: bytes.count, confinedTo: scoped.path, previous: initial.file)
        XCTAssertEqual(changed.data, replacement)
        XCTAssertFalse(changed.file.identity.refersToSameEntry(as: initial.file.identity))
        XCTAssertEqual(try Data(contentsOf: links[1]), bytes)
    }

    func testScopedPictureReusesExactBytesButRejectsChangedContentAndEscapingReplacement() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let scoped = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true)
        let base = scoped.appendingPathComponent("reader.md")
        let asset = scoped.appendingPathComponent("badge.svg")
        func svg(_ width: Int) -> Data {
            Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(width)\" height=\"36\"><rect width=\"\(width)\" height=\"36\" fill=\"orange\"/></svg>".utf8)
        }
        let original = svg(40)
        let changed = svg(72)
        XCTAssertEqual(original.count, changed.count)
        try original.write(to: asset)
        let url = try XCTUnwrap(URL(string: "badge.svg"))
        let resource = PreviewResource(path: base.path, directory: scoped.path, backend: LocalWorkspaceBackend.shared)
        let first = try await resource.picture(url, reusing: nil)
        XCTAssertNotNil(first.version?.localFile)
        let unchanged = try await resource.picture(url, reusing: first)
        XCTAssertEqual(unchanged.picture.id, first.picture.id)

        // A new inode with identical bytes still keeps the accepted picture.
        try original.write(to: asset, options: .atomic)
        let replacedBySameBytes = try await resource.picture(url, reusing: unchanged)
        XCTAssertEqual(replacedBySameBytes.picture.id, first.picture.id)

        // An in-place same-size rewrite with restored mtime is different data.
        let mtime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: asset.path)[.modificationDate] as? Date)
        try changed.write(to: asset)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: asset.path)
        let next = try await resource.picture(url, reusing: replacedBySameBytes)
        XCTAssertNotEqual(next.picture.id, first.picture.id)
        XCTAssertEqual(next.picture.pointSize, CGSize(width: 72, height: 36))

        let outside = root.appendingPathComponent("outside.svg")
        try changed.write(to: outside)
        try FileManager.default.removeItem(at: asset)
        try FileManager.default.createSymbolicLink(at: asset, withDestinationURL: outside)
        do {
            _ = try await resource.picture(url, reusing: next)
            XCTFail("Refreshing a cached picture must still verify today's file confinement")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
    }

    func testHTMLKeepsTheCurrentPageForNoopAssetRefreshButLoadsChangedCSS() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("page.html")
        let stylesheet = root.appendingPathComponent("theme.css")
        let resource = PreviewResource(path: file.path, directory: root.path, backend: LocalWorkspaceBackend.shared)
        let source = "<!doctype html><link rel=\"stylesheet\" href=\"theme.css\"><p>Reading</p>"
        try Data("p { color: rgb(255, 0, 0); }".utf8).write(to: stylesheet)
        let preview = HTMLPreview()
        defer { preview.retire() }
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 500, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = preview.webView
        window.orderBack(nil)
        defer { window.close() }

        func display(assets: UInt) async {
            await preview.display(source, resource: resource, target: "same-target",
                                  request: "same-source", assets: assets) { true }
        }
        func color() async -> String? {
            guard !preview.webView.isLoading else { return nil }
            return try? await preview.webView.evaluateJavaScript(
                "getComputedStyle(document.querySelector('p')).color", contentWorld: .defaultClient) as? String
        }

        await display(assets: 0)
        try await wait { await color() == "rgb(255, 0, 0)" }
        let initialPage = try XCTUnwrap(preview.webView.url)
        await display(assets: 1)
        XCTAssertEqual(preview.webView.url, initialPage)
        XCTAssertFalse(preview.webView.isLoading, "A no-op asset check must not start another navigation")

        try Data("p { color: rgb(0, 128, 0); }".utf8).write(to: stylesheet, options: .atomic)
        await display(assets: 2)
        try await wait { await color() == "rgb(0, 128, 0)" }
        XCTAssertNotEqual(preview.webView.url, initialPage)
    }

    func testGitStatusAndFocusKeepMountedReaderWhileActualGitAssetAndSourceChangesUpdate() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String]) throws {
            let result = GitCommandExecution.run(arguments, in: root.path, timeout: 10)
            guard result.status == 0 else {
                XCTFail(result.stderr)
                throw CancellationError()
            }
        }
        for arguments in [
            ["init", "-q", "-b", "main"], ["config", "user.name", "Preview Test"],
            ["config", "user.email", "preview@example.invalid"], ["config", "commit.gpgsign", "false"],
        ] { try git(arguments) }
        let document = root.appendingPathComponent("reader.md")
        let unrelated = root.appendingPathComponent("unrelated.txt")
        let asset = root.appendingPathComponent("badge.svg")
        let filler = (0..<80).map { "Ordinary paragraph \($0)." }.joined(separator: "\n\n")
        let trailing = (0..<40).map { "Trailing paragraph \($0)." }.joined(separator: "\n\n")
        let source = """
            # Reader

            ![assetfallback](badge.svg)

            readerneedle

            <details><summary>Detail</summary><p>Paragraph</p></details>

            # Fold

            Hidden body

            # Scroll

            \(filler)

            readerneedle

            \(trailing)
            """
        try Data(source.utf8).write(to: document)
        try Data("initial\n".utf8).write(to: unrelated)
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"36\"><rect width=\"40\" height=\"36\" fill=\"orange\"/></svg>".utf8)
            .write(to: asset)
        try git(["add", "."])
        try git(["commit", "-qm", "Initial"])
        try FileManager.default.removeItem(at: asset)

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(document.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected a native FileTab") }
        try await file.waitForText()
        project.setFilePreviewMode(.preview, for: tab)

        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 740, height: 430),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        var observesWindowActivation = true
        let host = NSHostingView(rootView: FileViewerView(
            file: file, canFocus: { false }, presentationWindow: { [weak window] in observesWindowActivation ? window : nil },
            resourceDirectory: root.path
        ))
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return file.currentMarkdownSnapshot != nil && file.markdownFind?.window === window
        }
        let snapshot = try XCTUnwrap(file.currentMarkdownSnapshot)
        let find = try XCTUnwrap(file.markdownFind)
        let fold = try XCTUnwrap(snapshot.document.headingOutline.first { $0.anchor == "fold" })
        let detail = try XCTUnwrap(snapshot.document.detailIdentities.first)
        let image = try XCTUnwrap(snapshot.document.blocks.compactMap { block -> NSRange? in
            if case .image(_, _, let range) = block.content { return range }
            return nil
        }.first)
        file.markdownCollapsedHeadings.insert(fold.identity)
        file.markdownDetailsState.toggle(detail, initiallyOpen: false)

        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try XCTUnwrap(scrollView(host))
        func request(query: String) -> MarkdownReaderFind.Request {
            .init(revision: file.textPreviewRequestID, query: query,
                  expanded: file.markdownDetailsState.expanded, collapsed: file.markdownCollapsedHeadings,
                  fallbacks: [image: "assetfallback"])
        }
        find.present()
        find.query = "readerneedle"
        let search = request(query: "readerneedle")
        try await wait {
            host.layoutSubtreeIfNeeded()
            return find.result(for: search)?.count == 2
        }
        find.navigate(forward: true, request: search)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return find.current == 1 && scroll.contentView.bounds.minY > 500
        }
        // The native host reconciles lazy offscreen row estimates on its
        // first owning-key notification even with FileViewer refresh disabled.
        // Establish the actual viewport after that control, not a tail estimate.
        let beforeNativeActivation = file.previewAssetRevision
        observesWindowActivation = false
        for _ in 0..<3 {
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(file.previewAssetRevision, beforeNativeActivation)
        XCTAssertTrue(file.currentMarkdownSnapshot === snapshot)
        XCTAssertEqual(find.current, 1)
        observesWindowActivation = true

        var lastGeometry: (CGFloat, CGFloat)?
        var stableTicks = 0
        try await wait {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let height = scroll.documentView?.frame.height else { return false }
            let y = scroll.contentView.bounds.minY
            let fitsBelowMatch = height - scroll.contentView.bounds.maxY > 250
            stableTicks = fitsBelowMatch && lastGeometry?.0 == y && lastGeometry?.1 == height ? stableTicks + 1 : 0
            lastGeometry = (y, height)
            return stableTicks >= 5
        }
        let readingOffset = scroll.contentView.bounds.minY
        let documentHeight = try XCTUnwrap(scroll.documentView?.frame.height)
        let sourceAnchor = try XCTUnwrap(file.markdownReadingOffset)
        let assetRevision = file.previewAssetRevision
        func assertReaderUnchanged(checkDocumentHeight: Bool = true, line: UInt = #line) throws {
            XCTAssertTrue(file.currentMarkdownSnapshot === snapshot, line: line)
            XCTAssertTrue(file.markdownFind === find, line: line)
            XCTAssertEqual(find.current, 1, line: line)
            XCTAssertEqual(find.result(for: search)?.count, 2, line: line)
            XCTAssertEqual(file.markdownReadingOffset, sourceAnchor, line: line)
            XCTAssertEqual(scroll.contentView.bounds.minY, readingOffset, accuracy: 1, line: line)
            if checkDocumentHeight {
                XCTAssertEqual(try XCTUnwrap(scroll.documentView?.frame.height), documentHeight, accuracy: 1, line: line)
            }
            XCTAssertEqual(file.markdownCollapsedHeadings, [fold.identity], line: line)
            XCTAssertEqual(file.markdownDetailsState.expanded[detail], true, line: line)
        }
        func trace(_ phase: String) {
            print("PREVIEW-REFRESH \(phase): y=\(scroll.contentView.bounds.minY), height=\(scroll.documentView?.frame.height ?? 0), source=\(String(describing: file.markdownSourceOffset)), reader=\(String(describing: file.markdownReadingOffset)), assets=\(file.previewAssetRevision)")
        }
        trace("settled")

        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        trace("layout-only control")
        try assertReaderUnchanged()

        let status = GitStatusModel()
        status.sync(root: root.path)
        try await wait { status.hasResolvedStatus && !status.isRefreshing }
        try Data("unrelated edit\n".utf8).write(to: unrelated)
        try await wait {
            status.changedEntries.contains { $0.path == "unrelated.txt" } && !status.isRefreshing
        }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        trace("after pure status")
        XCTAssertEqual(file.previewAssetRevision, assetRevision)
        try assertReaderUnchanged()

        file.refreshWhenSelected()
        try await file.waitForText()
        host.layoutSubtreeIfNeeded()
        trace("after source-only verification")
        XCTAssertEqual(file.previewAssetRevision, assetRevision)
        try assertReaderUnchanged()

        file.refreshPreviewAssets()
        try await wait {
            host.layoutSubtreeIfNeeded()
            return file.previewAssetRevision > assetRevision
        }
        try await Task.sleep(for: .milliseconds(150))
        trace("after asset-only verification")
        try assertReaderUnchanged()

        let otherWindow = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        let beforeOtherWindow = file.previewAssetRevision
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: otherWindow)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        trace("after unrelated window activation")
        XCTAssertEqual(file.previewAssetRevision, beforeOtherWindow)
        try assertReaderUnchanged()

        file.refreshPreviewAssets()
        file.refreshWhenSelected()
        try await file.waitForText()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        trace("after combined source and assets without window event")
        try assertReaderUnchanged()

        for activation in 1...3 {
            let revisionBeforeFocus = file.previewAssetRevision
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            try await file.waitForText()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            trace("after own-window activation \(activation)")
            XCTAssertEqual(file.previewAssetRevision, revisionBeforeFocus + 1)
            try assertReaderUnchanged(checkDocumentHeight: false)
        }

        find.query = "assetfallback"
        let missing = request(query: "assetfallback")
        try await wait {
            host.layoutSubtreeIfNeeded()
            return find.result(for: missing)?.count == 1 && scroll.contentView.bounds.minY < 100
        }
        try git(["restore", "--", "badge.svg"])
        let beforeRestore = file.previewAssetRevision
        application.reloadAfterGitAction(repository: root.path, scope: "local", affectedPaths: [asset.path])
        let recovered = MarkdownReaderFind.Request(revision: file.textPreviewRequestID, query: find.query,
                                                   expanded: file.markdownDetailsState.expanded,
                                                   collapsed: file.markdownCollapsedHeadings)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return find.result(for: recovered)?.count == 0
        }
        XCTAssertGreaterThan(file.previewAssetRevision, beforeRestore)
        XCTAssertTrue(file.currentMarkdownSnapshot === snapshot)
        XCTAssertTrue(file.markdownFind === find)

        try Data("# Changed from disk\n\nnew source".utf8).write(to: document)
        application.reloadAfterGitAction(repository: root.path, scope: "local", affectedPaths: [document.path])
        try await wait {
            host.layoutSubtreeIfNeeded()
            return file.currentMarkdownSnapshot?.document.headingOutline.first?.anchor == "changed-from-disk"
        }
        XCTAssertFalse(file.currentMarkdownSnapshot === snapshot)
        XCTAssertFalse(file.isDirty)
    }
}

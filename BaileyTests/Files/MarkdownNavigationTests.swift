import AppKit
import Foundation
import XCTest
@testable import Bailey

@MainActor
final class MarkdownNavigationTests: XCTestCase {

    func testNewMarkdownFilesInheritTheRecentSurfaceButDiffAndExistingTabsKeepTheirModes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        func path(_ name: String) throws -> String {
            let url = root.appending(path: name)
            try Data("# Document\n".utf8).write(to: url)
            return url.path
        }
        func displayed(_ mode: FilePreviewMode, path: String) throws -> PaneTab {
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else {
                throw CocoaError(.fileReadUnknown)
            }
            XCTAssertEqual(file.path, path)
            XCTAssertEqual(project.filePreviewMode(for: tab), mode)
            return tab
        }

        let a = try path("a.md")
        project.openFile(a)
        let first = try displayed(.source, path: a)
        project.setFilePreviewMode(.preview, for: first)
        let b = try path("b.MARKDOWN")
        project.openLocalFile(b)
        _ = try displayed(.preview, path: b)
        let c = try path("c.md")
        project.browseFile(c)
        _ = try displayed(.preview, path: c)
        let source = try path("source.swift")
        project.openFile(source)
        _ = try displayed(.source, path: source)
        let d = try path("d.md")
        project.openFile(d)
        let fourth = try displayed(.preview, path: d)

        project.openDiff(repoRoot: root.path, path: "d.md", staged: false, untracked: true, origPath: nil)
        let diffTab = try XCTUnwrap(project.selectedTab)
        guard case .diff(let diff) = diffTab.content else { return XCTFail("Expected Git Diff") }
        XCTAssertFalse(diff.showsVersionPreview)
        let e = try path("e.md")
        project.openFile(e)
        let fifth = try displayed(.preview, path: e)
        project.setFilePreviewMode(.source, for: fifth)
        let f = try path("f.md")
        project.openFile(f)
        _ = try displayed(.source, path: f)
        project.openFile(d)
        XCTAssertTrue(try displayed(.preview, path: d) === fourth)
        project.setFilePreviewMode(.sideBySide, for: fourth)
        project.dock.select(.filePreview(fourth.id))
        let g = try path("g.md")
        project.openFile(g)
        _ = try displayed(.preview, path: g)
        XCTAssertEqual(project.filePreviewMode(for: fourth), .sideBySide)
        project.selectTab(first.id)
        project.openFile(a)
        XCTAssertTrue(try displayed(.preview, path: a) === first)

        let other = Project(customDirectory: root.path, layout: .init())
        defer { other.terminateAll() }
        other.openFile(a)
        XCTAssertEqual(other.filePreviewMode(for: try XCTUnwrap(other.selectedTab)), .source)
    }

    func testMarkdownWebLinksFollowLiveBrowserPreferenceWithoutChangingLocalNavigation() async throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "README.md")
        let detail = root.appending(path: "详情.md")
        let original = "# Start\n[Web](https://example.com/中文?q=1#section)\n[Local](详情.md)\n"
        try Data(original.utf8).write(to: index)
        try Data("# Detail\n".utf8).write(to: detail)
        let suite = "bailey.external-browser.\(UUID().uuidString)"
        let languageDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { languageDefaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(configURL: root.appending(path: "config.toml"),
                                   languageDefaults: languageDefaults, languageDomain: suite)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openLocalFile(index.path)
        let tab = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Missing Markdown file") }
        try await file.waitForText()
        let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        let web = try XCTUnwrap(URL(string: "https://example.invalid/中文.md?q=1#section"))
        let loopback = try XCTUnwrap(URL(string: "http://127.0.0.1:9/browser-preference"))
        var handedOff: [URL] = []
        var acceptsHandoff = true
        func open(_ action: MarkdownNavigation, current: Bool = true) async -> Bool {
            await project.openMarkdownLink(action, from: file, origin: .tab(tab.id), in: group.id,
                isCurrent: { current }, settings: settings, openInSystemBrowser: {
                    handedOff.append($0)
                    return acceptsHandoff
                })
        }

        for action in [MarkdownNavigation.reader(web), .sourceURL(loopback)] {
            project.setFilePreviewMode(action.fromSource ? .source : .preview, for: tab)
            let before = project.tabs.count
            let opened = await open(action)
            XCTAssertTrue(opened)
            XCTAssertEqual(handedOff.last, action.url)
            XCTAssertEqual(project.tabs.count, before)
            XCTAssertEqual(project.focusedTab?.id, tab.id)
        }
        let handoffCount = handedOff.count
        let stale = await open(.reader(web), current: false)
        XCTAssertFalse(stale)
        XCTAssertEqual(handedOff.count, handoffCount)
        let unsafe = await open(.reader(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
        XCTAssertFalse(unsafe)
        XCTAssertEqual(handedOff.count, handoffCount)

        project.setFilePreviewMode(.preview, for: tab)
        acceptsHandoff = false
        let rejected = await open(.reader(web))
        XCTAssertFalse(rejected, "A rejected system handoff must remain visible as a link failure")
        XCTAssertEqual(project.tabs.count, 1, "A failed handoff must not silently open an embedded browser")

        settings.openWebLinksInDefaultBrowser = false
        let embedded = await open(.reader(loopback))
        XCTAssertTrue(embedded)
        XCTAssertEqual(project.tabs.count, 2)
        guard case .browser? = project.focusedContent else {
            return XCTFail("Opting into Bailey must create a real browser tab")
        }
        XCTAssertEqual(handedOff.count, handoffCount + 1, "The embedded route must not also invoke the system browser")
        project.selectTab(tab.id)

        settings.openWebLinksInDefaultBrowser = true
        acceptsHandoff = true
        let local = await open(.reader(try XCTUnwrap(URL(string: "详情.md"))))
        XCTAssertTrue(local)
        guard case .file(let destination)? = project.focusedContent else { return XCTFail("Missing local target") }
        XCTAssertEqual(destination.path, detail.path)
        XCTAssertTrue(destination.showsFilePreview, "An unanchored reader link must already display Markdown Preview")
        XCTAssertEqual(handedOff.count, handoffCount + 1)
        project.selectTab(tab.id)
        project.setFilePreviewMode(.source, for: tab)
        let anchor = await open(.sourceURL(try XCTUnwrap(URL(string: "#start"))))
        XCTAssertTrue(anchor)
        XCTAssertEqual(project.focusedTab?.id, tab.id)
        XCTAssertEqual(file.pendingMarkdownSource?.offset, 0)
        XCTAssertEqual(handedOff.count, handoffCount + 1)
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), original)
    }

    func testHTMLLinksOpenScopedFilesInTheirPageMode() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let root = parent.appending(path: "project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let source = root.appending(path: "index.html")
        let target = root.appending(path: "page.html")
        let outside = parent.appending(path: "private.html")
        for url in [source, target, outside] { try "<p>Page</p>".write(to: url, atomically: true, encoding: .utf8) }
        let escaped = root.appending(path: "escape.html")
        try FileManager.default.createSymbolicLink(at: escaped, withDestinationURL: outside)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(source.path)
        let tab = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected the HTML source") }
        try await file.waitForText()
        let group = try XCTUnwrap(project.dock.activeGroupID)
        func follow(_ url: URL) async -> Bool {
            await project.openMarkdownLink(.htmlPath(url.path, fragment: nil), from: file,
                                           origin: .tab(tab.id), in: group, isCurrent: { true })
        }
        let sourceMode = await follow(target)
        XCTAssertFalse(sourceMode)
        project.setFilePreviewMode(.preview, for: tab)
        let escapedMode = await follow(escaped)
        XCTAssertFalse(escapedMode)
        XCTAssertEqual(project.tabs.count, 1)
        let opened = await follow(target)
        XCTAssertTrue(opened)
        guard case .file(let destination)? = project.focusedContent else { return XCTFail("Missing the linked HTML tab") }
        XCTAssertEqual(destination.path, target.path)
        XCTAssertTrue(destination.showsFilePreview)
    }

    func testReaderLinksOpenMarkdownBeforePresentationAndLeaveOtherFormatsAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appending(path: "Docs"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        try Data("# Index".utf8).write(to: index)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(index.path)
        let origin = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = origin.content else { return XCTFail("Missing origin") }
        try await file.waitForText()
        let group = try XCTUnwrap(project.dock.activeGroupID)

        for (name, reference, contents, expected) in [
            ("Guide.md", "./Docs/Guide.md", "# Guide", FilePreviewMode.preview),
            ("章节 #100%.MARKDOWN", "Docs/章节%20%23100%25.MARKDOWN#",
             "# Chapter", .preview),
            ("Draft.mdx", "Docs/Draft.mdx?raw=true", "", .preview),
            ("Source.md", "Docs/Source.md", "# Source", .source),
            ("Guide.md:2", "./Docs/Guide.md:2", "A literal filename", .source),
            ("Text.txt", "Docs/Text.txt", "Native text", .source),
            ("Page.html", "Docs/Page.html", "<p>HTML obeys its own default.</p>", .source),
            ("Sheet.csv", "Docs/Sheet.csv", "key,value\none,two", .preview),
        ] {
            let target = root.appending(path: "Docs").appending(path: name)
            try Data(contents.utf8).write(to: target)
            project.selectTab(origin.id)
            let fromSource = name == "Source.md"
            project.setFilePreviewMode(fromSource ? .source : .preview, for: origin)
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(reference))
            var firstPresentedMode: FilePreviewMode?
            project.onSnapshotChange = {
                guard firstPresentedMode == nil, let tab = project.focusedTab,
                      case .file(let destination) = tab.content, destination.path == target.path else { return }
                firstPresentedMode = project.filePreviewMode(for: tab)
            }
            let opened = await project.openMarkdownLink(fromSource ? .sourceURL(url) : .reader(url),
                from: file, origin: .tab(origin.id), in: group, isCurrent: { true })
            project.onSnapshotChange = nil
            XCTAssertTrue(opened, name)
            let tab = try XCTUnwrap(project.focusedTab)
            guard case .file(let destination) = tab.content else { return XCTFail("Missing destination for \(name)") }
            XCTAssertEqual(destination.path, target.path, name)
            XCTAssertEqual(firstPresentedMode, expected, "The first presentation must have the final mode for \(name)")
            XCTAssertEqual(project.filePreviewMode(for: tab), expected, name)
            XCTAssertEqual(project.dock.activeGroupID, group, name)
            XCTAssertNil(destination.pendingMarkdownFragment, name)
            try await destination.waitForText()
            XCTAssertEqual(destination.text, contents, name)
        }
    }

    func testReaderLinksSurviveAnExistingTargetsFailedOrStaleRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        let recovering = root.appending(path: "Recovered.md")
        let changed = root.appending(path: "Changed.md")
        try Data("# Index".utf8).write(to: index)
        try Data("# Before".utf8).write(to: changed)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(recovering.path)
        let recoveredTab = try XCTUnwrap(project.focusedTab)
        guard case .file(let recovered) = recoveredTab.content else { return XCTFail("Missing original failed tab") }
        do {
            try await recovered.waitForText()
            XCTFail("The original read must fail before the target exists")
        } catch {
            guard case .unavailable = recovered.content else { return XCTFail("Expected the actual previous read error") }
        }
        project.openFile(changed.path)
        let changedTab = try XCTUnwrap(project.focusedTab)
        guard case .file(let reloaded) = changedTab.content else { return XCTFail("Missing original loaded tab") }
        try await reloaded.waitForText()
        project.openFile(index.path)
        let origin = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = origin.content else { return XCTFail("Missing reader") }
        try await file.waitForText()
        project.setFilePreviewMode(.preview, for: origin)
        let group = try XCTUnwrap(project.dock.activeGroupID)

        let nowAvailable = "# Found\n"
        let newer = "# New heading\n"
        try Data(nowAvailable.utf8).write(to: recovering)
        try Data(newer.utf8).write(to: changed)

        for (reference, tab, destination, text, expectedAnchor) in [
            ("Recovered.md", recoveredTab, recovered, nowAvailable, nil),
            ("Changed.md#new-heading", changedTab, reloaded, newer, "new-heading"),
        ] as [(String, PaneTab, FileTab, String, String?)] {
            project.selectTab(origin.id)
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(reference))
            let opened = await project.openMarkdownLink(.reader(url), from: file, origin: .tab(origin.id),
                                                        in: group, isCurrent: { true })
            XCTAssertTrue(opened)
            XCTAssertTrue(project.focusedTab === tab)
            XCTAssertEqual(project.tabs.count, 3)
            // Re-creating the View would start this same refresh via its onAppear.
            destination.refreshWhenSelected()
            XCTAssertNil(destination.readyMarkdownFragment, "A link cannot navigate obsolete text while the read is in flight")
            try await destination.waitForText()
            XCTAssertEqual(destination.text, text)
            XCTAssertEqual(project.filePreviewMode(for: tab), .preview)
            XCTAssertEqual(destination.readyMarkdownFragment, expectedAnchor)
            guard let expectedAnchor else { continue }
            let reader = UUID()
            await destination.retainMarkdown(reader)?.value
            XCTAssertNotNil(destination.currentMarkdownSnapshot?.document.navigationIndex.anchorTarget(expectedAnchor))
            destination.releaseMarkdown(reader)
        }
    }

    func testReaderLinkReusesDirtyMarkdownAndReplacesAnUnconsumedAnchor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        let guide = root.appending(path: "Guide.md")
        let original = "# Guide\n"
        let draft = original + "\n## Draft section\n"
        try Data("# Index".utf8).write(to: index)
        try Data(original.utf8).write(to: guide)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(guide.path)
        let destination = try XCTUnwrap(project.focusedTab)
        guard case .file(let target) = destination.content else { return XCTFail("Missing destination") }
        try await target.waitForText()
        target.autoSaveSuspendedForClose = true
        let storage = target.nativeTextStorage
        let undo = target.documentUndoManager
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: draft)
        project.openFile(index.path)
        let origin = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = origin.content else { return XCTFail("Missing origin") }
        try await file.waitForText()
        project.setFilePreviewMode(.preview, for: origin)
        let group = try XCTUnwrap(project.dock.activeGroupID)

        func follow(_ reference: String, fromSource: Bool = false) async throws {
            project.selectTab(origin.id)
            project.setFilePreviewMode(fromSource ? .source : .preview, for: origin)
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(reference))
            let opened = await project.openMarkdownLink(fromSource ? .sourceURL(url) : .reader(url),
                from: file, origin: .tab(origin.id), in: group, isCurrent: { true })
            XCTAssertTrue(opened)
            XCTAssertTrue(project.focusedTab === destination)
            XCTAssertEqual(project.tabs.count, 2)
        }

        try await follow("Guide.md")
        XCTAssertEqual(project.filePreviewMode(for: destination), .preview)
        try await follow("Guide.md", fromSource: true)
        XCTAssertEqual(project.filePreviewMode(for: destination), .preview,
                       "An ordinary source link retains the display mode of an existing target")
        let reader = UUID()
        await target.retainMarkdown(reader)?.value
        XCTAssertNotNil(target.currentMarkdownSnapshot?.document.navigationIndex.anchorTarget("draft-section"))
        target.releaseMarkdown(reader)
        // Same-document references with paths go through Project rather than
        // the reader's short form "#draft-section" handler.
        let pending = try XCTUnwrap(MarkdownNavigation.documentURL("Guide.md#draft-section"))
        for action in [MarkdownNavigation.reader(pending), .reader(try XCTUnwrap(URL(string: "Guide.md")))] {
            let opened = await project.openMarkdownLink(action, from: target, origin: .tab(destination.id),
                                                        in: group, isCurrent: { true })
            XCTAssertTrue(opened)
            XCTAssertTrue(project.focusedTab === destination)
            XCTAssertEqual(project.tabs.count, 2)
            XCTAssertEqual(target.readyMarkdownFragment, action.url == pending ? "draft-section" : nil)
        }
        try await follow("Guide.md:3:4")
        XCTAssertEqual(project.filePreviewMode(for: destination), .source)
        XCTAssertEqual(target.pendingMarkdownSource?.offset, (draft as NSString).range(of: "Draft").location)
        XCTAssertTrue(target.nativeTextStorage === storage)
        XCTAssertTrue(target.documentUndoManager === undo)
        XCTAssertEqual(target.text, draft)
        XCTAssertTrue(target.isDirty)
        XCTAssertEqual(try Data(contentsOf: guide), Data(original.utf8))
    }

    @MainActor
    private final class PausedMarkdownParser {
        private enum Failure: Error { case requested }

        @MainActor
        final class Parse {
            let started = XCTestExpectation(description: "Parser reached its controlled suspension")
            let cancelled = XCTestExpectation(description: "Cancellation reached the actual parser")
            var resume: CheckedContinuation<Bool, Never>?

            func finish(failing: Bool = false) {
                let continuation = resume
                resume = nil
                continuation?.resume(returning: failing)
            }
        }

        let parses: [Parse]
        private var next = 0

        init(count: Int = 1) { parses = (0..<count).map { _ in Parse() } }

        func run(_ source: String) async throws -> MarkdownDocument {
            let parse = try XCTUnwrap(parses.indices.contains(next) ? parses[next] : nil,
                                      "Only the expected shared parser calls may run")
            next += 1
            let cancelled = parse.cancelled
            return try await withTaskCancellationHandler {
                let document = try await MarkdownDocument.parse(source)
                // Emulate a parser stage that cannot stop cooperatively until
                // it returns: the caller must release its lease before this.
                let failing = await withCheckedContinuation {
                    parse.resume = $0
                    parse.started.fulfill()
                }
                if failing { throw Failure.requested }
                return document
            } onCancel: { cancelled.fulfill() }
        }

        func finishAll() { parses.forEach { $0.finish() } }
    }

    private func markdownFile(_ url: URL, parser: PausedMarkdownParser) async throws -> FileTab {
        try Data("# Waiting\n".utf8).write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           parseMarkdown: parser.run)
        try await file.waitForText()
        return file
    }

    private func startNavigation(_ file: FileTab, returned: XCTestExpectation)
        -> Task<MarkdownNavigationIndex?, Never> {
        Task {
            let result = await file.sourceNavigation()
            returned.fulfill()
            return result
        }
    }

    /// Observe the exact shared Task without keeping an additional reader lease.
    private func observedProducer(for file: FileTab) throws -> Task<Void, Never> {
        let observer = UUID()
        defer { file.releaseMarkdown(observer) }
        return try XCTUnwrap(file.retainMarkdown(observer))
    }

    func testCancelingLastSourceNavigationStopsItsProducerAndCannotPublishToItsReplacement() async throws {
        let parser = PausedMarkdownParser(count: 2)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).md")
        let file = try await markdownFile(url, parser: parser)
        defer { file.retireContent(); parser.finishAll(); try? FileManager.default.removeItem(at: url) }
        let returned = expectation(description: "Cancelled source navigation returned while its parser was blocked")
        let source = startNavigation(file, returned: returned)
        let old = parser.parses[0]
        await fulfillment(of: [old.started], timeout: 3)
        let obsolete = try observedProducer(for: file)

        source.cancel()
        await fulfillment(of: [old.cancelled, returned], timeout: 3)
        XCTAssertTrue(obsolete.isCancelled)
        XCTAssertNil(file.markdownSnapshot)

        let reader = UUID()
        let replacement = try XCTUnwrap(file.retainMarkdown(reader))
        defer { file.releaseMarkdown(reader) }
        XCTAssertNotEqual(replacement, obsolete, "A same-version reader must not join a retired producer")
        if replacement == obsolete { old.finish(); return }
        let current = parser.parses[1]
        await fulfillment(of: [current.started], timeout: 3)
        old.finish()
        await obsolete.value
        let cancelledResult = await source.value
        XCTAssertNil(cancelledResult)
        XCTAssertNil(file.markdownSnapshot, "A late old result must not publish as the new reader's result")
        XCTAssertFalse(replacement.isCancelled)
        current.finish()
        await replacement.value
        XCTAssertNotNil(file.currentMarkdownSnapshot?.document.navigationIndex.anchorTarget("waiting"))
        file.releaseMarkdown(reader)
        XCTAssertNil(file.markdownSnapshot)
    }

    func testCancelingSourceNavigationDoesNotWaitForOrCancelAnotherReader() async throws {
        let parser = PausedMarkdownParser()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).md")
        let file = try await markdownFile(url, parser: parser)
        defer { file.retireContent(); parser.finishAll(); try? FileManager.default.removeItem(at: url) }
        let returned = expectation(description: "Source navigation left without waiting for the live reader's parse")
        let source = startNavigation(file, returned: returned)
        let parse = parser.parses[0]
        await fulfillment(of: [parse.started], timeout: 3)
        let reader = UUID()
        let shared = try XCTUnwrap(file.retainMarkdown(reader))
        defer { file.releaseMarkdown(reader) }

        source.cancel()
        await fulfillment(of: [returned], timeout: 3)
        XCTAssertFalse(shared.isCancelled)
        XCTAssertNil(file.markdownSnapshot, "The reader must still be waiting for its own result")
        parse.finish()
        await shared.value
        let cancelledResult = await source.value
        XCTAssertNil(cancelledResult)
        XCTAssertNotNil(file.currentMarkdownSnapshot?.document.navigationIndex.anchorTarget("waiting"))
        file.releaseMarkdown(reader)
        XCTAssertNil(file.markdownSnapshot, "The cancelled navigation must no longer count as a consumer")
        XCTAssertNil(file.currentSourceNavigation, "No source result was accepted")
    }

    func testClosingTheTabEndsPendingSourceNavigationAndRejectsLateProjection() async throws {
        let parser = PausedMarkdownParser()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).md")
        let file = try await markdownFile(url, parser: parser)
        defer { file.retireContent(); parser.finishAll(); try? FileManager.default.removeItem(at: url) }
        let project = Project(customDirectory: url.deletingLastPathComponent().path, layout: .init())
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        let returned = expectation(description: "Closing retires the awaiting navigation immediately")
        let source = startNavigation(file, returned: returned)
        let parse = parser.parses[0]
        await fulfillment(of: [parse.started], timeout: 3)
        let producer = try observedProducer(for: file)

        project.close(tab)
        XCTAssertTrue(project.tabs.isEmpty)
        await fulfillment(of: [parse.cancelled, returned], timeout: 3)
        XCTAssertTrue(producer.isCancelled)
        parse.finish()
        await producer.value
        source.cancel()
        let cancelledResult = await source.value
        XCTAssertNil(cancelledResult)
        XCTAssertNil(file.currentSourceNavigation)
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertNil(file.retainMarkdown(UUID()))
    }

    func testCurrentParserFailureWakesSourceNavigationAndLeavesReaderFailureVisible() async throws {
        let parser = PausedMarkdownParser()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).md")
        let file = try await markdownFile(url, parser: parser)
        defer { file.retireContent(); parser.finishAll(); try? FileManager.default.removeItem(at: url) }
        let returned = expectation(description: "A failed current parse wakes source navigation")
        let source = startNavigation(file, returned: returned)
        let parse = parser.parses[0]
        await fulfillment(of: [parse.started], timeout: 3)
        let reader = UUID()
        let producer = try XCTUnwrap(file.retainMarkdown(reader))
        defer { file.releaseMarkdown(reader) }

        parse.finish(failing: true)
        await fulfillment(of: [returned], timeout: 3)
        source.cancel()
        let failure = await source.value
        await producer.value
        XCTAssertNil(failure)
        XCTAssertTrue(file.markdownFailed, "The reader sees the failure for its current source revision")
        XCTAssertNil(file.currentMarkdownSnapshot)
        XCTAssertNil(file.refreshMarkdown(for: reader), "A current failure must not start a retry loop")
    }

    func testEditingWakesOldSourceNavigationWithoutWakingTheNewRequest() async throws {
        let parser = PausedMarkdownParser(count: 2)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).md")
        let file = try await markdownFile(url, parser: parser)
        defer { file.retireContent(); parser.finishAll(); try? FileManager.default.removeItem(at: url) }
        let oldReturned = expectation(description: "An actual native edit retires the obsolete waiter")
        let source = startNavigation(file, returned: oldReturned)
        let old = parser.parses[0]
        await fulfillment(of: [old.started], timeout: 3)
        let obsolete = try observedProducer(for: file)
        let edited = "# Current\n"
        file.nativeTextStorage.replaceCharacters(in: .init(location: 0, length: file.nativeTextStorage.length), with: edited)
        await fulfillment(of: [old.cancelled, oldReturned], timeout: 3)
        source.cancel()
        let oldResult = await source.value
        XCTAssertNil(oldResult)
        XCTAssertTrue(file.isDirty)

        let newReturned = expectation(description: "The new request resolves its own anchor")
        let newer = startNavigation(file, returned: newReturned)
        let current = parser.parses[1]
        await fulfillment(of: [current.started], timeout: 3)
        let currentTask = try observedProducer(for: file)
        XCTAssertNotEqual(obsolete, currentTask)
        old.finish()
        await obsolete.value
        XCTAssertNil(file.currentSourceNavigation)
        XCTAssertFalse(currentTask.isCancelled)
        current.finish()
        await fulfillment(of: [newReturned], timeout: 3)
        newer.cancel()
        let index = await newer.value
        await currentTask.value
        XCTAssertNotNil(index?.anchorTarget("current"))
        XCTAssertNil(index?.anchorTarget("waiting"))
        XCTAssertEqual(file.text, edited, "Retiring navigation does not lose the accepted native edit")
        XCTAssertNil(file.markdownSnapshot, "Source navigation keeps only its index, not a preview")
    }

    func testBareLinkCandidatesAreLocalAndResolveExistingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let docs = root.appending(path: "docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = PreviewResource(path: root.appending(path: "Index.md").path,
                                       directory: root.path, backend: LocalWorkspaceBackend.shared)
        let cases = ["./docs/O'Brien.md", "./docs/中文.md", "README", "docs/a(b).txt"]
        for token in cases {
            let path = root.appending(path: token).standardizedFileURL
            try Data("file".utf8).write(to: path)
            for wrapper in ["", "`", "\""] {
                let text = "🧪 text \(wrapper)\(token)\(wrapper), end" as NSString
                let range = text.range(of: token)
                for offset in range.location..<NSMaxRange(range) {
                    let hit = try XCTUnwrap(MarkdownSourceLink.bare(at: offset, in: text), token)
                    XCTAssertEqual(hit.range, range)
                    XCTAssertEqual(hit.action, .sourcePath(token))
                }
                let action = try XCTUnwrap(MarkdownSourceLink.bare(at: range.location, in: text)?.action)
                let result = try await resource.resolvedNavigation(action)
                XCTAssertEqual(result.path, path.path)
            }
        }
        let missing = "not-present.md" as NSString
        let action = try XCTUnwrap(MarkdownSourceLink.bare(at: 1, in: missing)?.action)
        do {
            _ = try await resource.resolvedNavigation(action)
            XCTFail("A nonexistent path must not resolve")
        } catch WorkspaceError.notFound {}
        let prose = "just words" as NSString
        XCTAssertNil(MarkdownSourceLink.bare(at: 1, in: prose))
        let long = (String(repeating: "a", count: 10_000) + ".md") as NSString
        XCTAssertNil(MarkdownSourceLink.bare(at: 5_000, in: long))
        let prefix = String(repeating: "x ", count: 65_536)
        let document = (prefix + "docs/中文.md") as NSString
        let range = document.range(of: "docs/中文.md")
        XCTAssertEqual(MarkdownSourceLink.bare(at: range.location, in: document)?.range, range)
    }

    func testSourceNavigationSharesAnchorIndexAndReleasesProjectionAcrossDocumentChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Index.md")
        let original = "[Jump](#before)\n\n# Before\n"
        try Data(original.utf8).write(to: url)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openLocalFile(url.path)
        let tab = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Missing file") }
        try await file.waitForText()
        XCTAssertNil(file.currentSourceNavigation)

        let reader = UUID()
        await file.retainMarkdown(reader)?.value
        weak var projection = file.currentMarkdownSnapshot
        let loaded = await file.sourceNavigation()
        let first = try XCTUnwrap(loaded)
        XCTAssertTrue(first === projection?.document.navigationIndex)
        file.releaseMarkdown(reader)
        XCTAssertNil(projection)
        XCTAssertTrue(file.currentSourceNavigation === first)

        let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        let opened = await project.openMarkdownLink(.sourceURL(try XCTUnwrap(URL(string: "#before"))),
            from: file, origin: .tab(tab.id), in: group.id, isCurrent: { true })
        XCTAssertTrue(opened)
        XCTAssertEqual(file.pendingMarkdownSource?.offset, (original as NSString).range(of: "# Before").location)
        XCTAssertTrue(file.currentSourceNavigation === first, "A source anchor must reuse the actual shared index")
        XCTAssertNil(file.markdownSnapshot, "Source navigation must not retain the reader projection")

        file.nativeTextStorage.replaceCharacters(in: (original as NSString).range(of: "Before"), with: "After!")
        XCTAssertNil(file.currentSourceNavigation)
        let edited = await file.sourceNavigation()
        let second = try XCTUnwrap(edited)
        XCTAssertFalse(second === first)
        XCTAssertNil(second.anchorTarget("before"))
        XCTAssertNotNil(second.anchorTarget("after"))
        XCTAssertNil(file.markdownSnapshot)

        await file.save()
        XCTAssertFalse(file.isDirty)
        file.deactivate()
        XCTAssertNil(file.currentSourceNavigation)
        let activeAgain = await file.sourceNavigation()
        XCTAssertNotNil(activeAgain)
        XCTAssertFalse(activeAgain === second)

        let reopenedReader = UUID()
        await file.retainMarkdown(reopenedReader)?.value
        let readerIndex = try XCTUnwrap(file.currentMarkdownSnapshot?.document.navigationIndex)
        XCTAssertTrue(file.currentSourceNavigation === readerIndex, "Reader mount must not retain two navigation indexes")
        file.releaseMarkdown(reopenedReader)
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertTrue(file.currentSourceNavigation === readerIndex)
        let renamed = root.appending(path: "Renamed.md")
        try FileManager.default.moveItem(at: url, to: renamed)
        file.updatePath(renamed.path)
        XCTAssertNil(file.currentSourceNavigation)
        let afterRename = await file.sourceNavigation()
        XCTAssertNotNil(afterRename)
        XCTAssertFalse(afterRename === activeAgain)
        file.retireContent()
        XCTAssertNil(file.currentSourceNavigation)
        XCTAssertNil(file.markdownSnapshot)
    }

    func testMarkdownHTMLAndReferenceLinksOpenExtensionlessFilesAndRespectRealColonNames() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        let body = """
            [literal](README:2)

            [located][build]

            [build]: Makefile:2:3

            <a href="LICENSE:2">license</a>
            """
        try Data(body.utf8).write(to: index)
        for name in ["README", "README:2", "Makefile", "LICENSE"] {
            try Data("abc\r\n中文text".utf8).write(to: root.appending(path: name))
        }
        let document = try await MarkdownDocument.parse(body)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        let rows = document.blocks.compactMap { block -> AttributedString? in
            guard case .paragraph(let nodes) = block.content else { return nil }
            return MarkdownNativeText.attributed(nodes)
        }
        let cases: [(label: String, token: String, file: String, offset: Int?)] = [
            ("literal", "README:2", "README:2", nil),
            ("located", "[located][build]", "Makefile", 7),
            ("license", #"href="LICENSE:2""#, "LICENSE", 5)
        ]
        for row in cases {
            let range = (body as NSString).range(of: row.token)
            let hit = try XCTUnwrap(document.navigationIndex.link(at: range.location + range.length / 2)?.action, row.token)
            let label = try XCTUnwrap(rows.first { String($0.characters) == row.label }, row.label)
            let readerURL = try XCTUnwrap(label.runs.first { $0.link != nil }?.link, row.label)
            XCTAssertEqual(hit.url, readerURL)
            for action in [hit, .reader(readerURL)] {
                project.openLocalFile(index.path)
                let tab = try XCTUnwrap(project.focusedTab)
                guard case .file(let source) = tab.content else { return XCTFail("Missing source") }
                try await source.waitForText()
                project.setFilePreviewMode(action.fromSource ? .source : .preview, for: tab)
                let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
                let opened = await project.openMarkdownLink(action, from: source, origin: .tab(tab.id),
                                                            in: group.id, isCurrent: { true })
                XCTAssertTrue(opened, row.label)
                guard case .file(let target)? = project.focusedContent else { return XCTFail("Missing destination") }
                XCTAssertEqual(target.path, root.appending(path: row.file).path)
                try await target.waitForText()
                XCTAssertEqual(target.pendingMarkdownSource?.offset, row.offset)
            }
        }
        for destination in ["custom:2", "https:2", "file:2"] {
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(destination))
            XCTAssertNotNil(url.scheme)
            XCTAssertFalse(MarkdownInline.isNavigable(url))
        }
    }
}

import AppKit
import Darwin
import SwiftUI
import TreeSitterClient
import XCTest
@testable import Bailey

@MainActor
final class GitPanelVisibilityTests: XCTestCase {
    private func nativeViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { nativeViews(in: $0) }
    }

    private func graphViewport(in root: NSView) -> NSScrollView? {
        nativeViews(in: root).compactMap { view in
            guard let keyboard = view as? TreeKeyboardView,
                  keyboard.accessibilityIdentifier() == "bailey.git.graph.keyboard" else { return nil }
            return keyboard.enclosingScrollView
        }.first
    }

    private func changesViewport(in root: NSView, above graph: NSScrollView) -> NSScrollView? {
        let graphFrame = graph.convert(graph.bounds, to: nil)
        return nativeViews(in: root).compactMap { $0 as? NSScrollView }.first {
            let frame = $0.convert($0.bounds, to: nil)
            return $0 !== graph && !$0.isDescendant(of: graph) && !graph.isDescendant(of: $0)
                && abs(frame.minX - graphFrame.minX) < 2
                && abs(frame.width - graphFrame.width) < 2
                && frame.minY >= graphFrame.maxY - 1 && frame.height > 0
        }
    }

    // These stress fixtures have a subject-only HEAD. The metadata line
    // still occupies intrinsic height; measure its mounted horizontal viewport
    // independently of the Graph document's total extent.
    private func headDetailsHeight(in scroll: NSScrollView, scale: CGFloat, precedingCommits: Int = 0) -> CGFloat? {
        guard let document = scroll.documentView, document.isFlipped,
              let graph = nativeViews(in: scroll).compactMap({ $0 as? TreeKeyboardView })
                .first(where: { $0.enclosingScrollView === scroll }) else { return nil }
        let top = graph.convert(NSPoint(x: graph.bounds.minX,
            y: graph.isFlipped ? graph.bounds.minY : graph.bounds.maxY), to: document).y
        let metadataTop = top + CGFloat(precedingCommits + 1) * RecentCommitsView.commitRowHeight(scale) + 6 * scale
        let metadata = nativeViews(in: scroll).compactMap { $0 as? NSScrollView }.first {
            guard $0 !== scroll else { return false }
            let rect = $0.convert($0.bounds, to: document)
            return abs(rect.minY - metadataTop) < 2 && rect.height > 0
        }
        return metadata.map { $0.bounds.height + 10 * scale }
    }

    func testChangesAndGraphHaveIndependentNativeViewports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitViewports-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String]) throws -> String {
            let result = GitCommandExecution.run(arguments, in: root.path)
            guard result.status == 0 else {
                throw NSError(domain: "GitViewports", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Bailey Git Viewports"])
        _ = try git(["config", "user.email", "fixture@invalid"])
        _ = try git(["config", "commit.gpgsign", "false"])
        try Data("seed\n".utf8).write(to: root.appendingPathComponent("seed.txt"))
        _ = try git(["add", "seed.txt"])
        _ = try git(["commit", "-qm", "Root"])
        let tree = try git(["rev-parse", "HEAD^{tree}"])
        var tip = try git(["rev-parse", "HEAD"])
        for index in 0..<65 {
            tip = try git(["commit-tree", tree, "-p", tip, "-m", "History \(index)"])
        }
        _ = try git(["update-ref", "refs/heads/main", tip])
        for index in 0..<160 {
            try Data("working change\n".utf8).write(to: root.appendingPathComponent("change-\(index).txt"))
        }
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.dock.select(.git)
        let model = GitStatusModel()
        defer { model.sync(root: "") }
        let config = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".toml")
        defer { try? FileManager.default.removeItem(at: config) }
        let settings = AppSettings(configURL: config)
        settings.gitViewMode = .list
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 360, height: 780),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: GitPanel(
            settings: settings, model: model, manager: manager, project: project, sshHost: nil,
            openFile: { _ in }, openDiff: { _, _ in }, openCommitDiff: { _, _ in }
        ))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)

        func views(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views)
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !model.canUseCurrentHistory || model.isRefreshing || model.changedEntries.count != 160 {
            guard .now < deadline else { return XCTFail("The real repository must load both lists") }
            try await settle()
        }
        for _ in 0..<10 { try await settle() }
        let scrolls = views(host).compactMap { $0 as? NSScrollView }.filter {
            $0.contentView.bounds.height > 40 && $0.contentView.bounds.width > 100
                && ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 100
        }.sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        XCTAssertEqual(scrolls.count, 2, "Changes and Graph must each own a scrollable native viewport")
        guard scrolls.count == 2 else { return }
        let changes = scrolls[0], graph = scrolls[1]
        let registered = views(host).compactMap { ($0 as? GitScrollViewportAnchor)?.enclosingScrollView }
        XCTAssertEqual(registered.count, 2)
        XCTAssertTrue(registered.contains { $0 === changes })
        XCTAssertTrue(registered.contains { $0 === graph })
        func wheelHosts() -> [GitScrollWheelView] {
            views(host).compactMap { $0 as? GitScrollWheelView }
        }
        XCTAssertEqual(wheelHosts().count, 1)
        settings.gitSmartScroll = false
        for _ in 0..<5 { try await settle() }
        XCTAssertTrue(wheelHosts().isEmpty, "Disabled smart scrolling must not retain an event monitor host")
        XCTAssertTrue(views(host).contains { $0 === changes })
        XCTAssertTrue(views(host).contains { $0 === graph })
        settings.gitSmartScroll = true
        for _ in 0..<5 { try await settle() }
        XCTAssertEqual(wheelHosts().count, 1)

        // Exercise the mounted adapter using real AppKit wheel events without
        // posting input to the shared desktop or depending on global focus.
        func wheel(_ viewport: NSScrollView, y: Int32, x: Int32 = 0,
                   flags: CGEventFlags = []) throws -> NSEvent? {
            let adapter = try XCTUnwrap(wheelHosts().first)
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                          wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
            cg.flags = flags
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            let location = viewport.convert(NSPoint(x: viewport.bounds.midX, y: viewport.bounds.midY), to: nil)
            return adapter.route(event, at: location)
        }
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(
                AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                kAXWindowsAttribute as CFString, &windows
            ).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)
        func attribute(_ node: NSObject, _ key: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(key)) else { return nil }
            return node.value(forKey: key)
        }
        func descendants(_ node: NSObject) -> [NSObject] {
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return [node] + children.flatMap(descendants)
        }
        func button(label: String) throws -> NSObject {
            let nodes = (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(descendants)
            return try XCTUnwrap(nodes.first {
                attribute($0, "accessibilityRole") as? String == "AXButton"
                    && attribute($0, "accessibilityLabel") as? String == label
            }, "Missing rendered button: " + label)
        }
        func rowFrame(label: String) throws -> NSRect {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return window.convertFromScreen(try XCTUnwrap(
                (attribute(try button(label: label), "accessibilityFrame") as? NSValue)?.rectValue
            ))
        }
        func pressDisclosure(_ label: String, collapsed: Bool) async throws {
            let target = try button(label: label)
            let selector = NSSelectorFromString("accessibilityPerformPress")
            typealias Action = @convention(c) (AnyObject, Selector) -> Bool
            XCTAssertTrue(target.responds(to: selector))
            guard target.responds(to: selector) else { return }
            let perform = unsafeBitCast(target.method(for: selector), to: Action.self)
            XCTAssertTrue(perform(target, selector))
            let expected = collapsed ? "Collapsed" : "Expanded"
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while .now < deadline {
                try await settle()
                if let current = try? button(label: label),
                   attribute(current, "accessibilityValue") as? String == expected { return }
            }
            XCTFail("Disclosure did not reach " + expected + ": " + label)
        }
        func assertCenteredGraphHeader(_ phase: String, viewport: NSScrollView,
                                       visibleChangesHeight: CGFloat? = nil) throws {
            let title = try rowFrame(label: String(localized: "GIT GRAPH", table: "Git"))
            let changesFrame = changes.convert(changes.bounds, to: nil)
            let graphFrame = viewport.convert(viewport.bounds, to: nil)
            // While Graph expands, Changes retains its native document viewport
            // behind the clipped visible region. Measure the visible boundary.
            let changesBottom = changesFrame.maxY - (visibleChangesHeight ?? changesFrame.height)
            let above = changesBottom - title.maxY
            let below = title.minY - graphFrame.maxY
            XCTAssertGreaterThanOrEqual(changesBottom, graphFrame.maxY, phase)
            XCTAssertEqual(above, below, accuracy: 1,
                           "\(phase): The fixed Graph heading must have balanced vertical spacing")
            XCTAssertEqual(above + below + title.height, 22, accuracy: 1,
                           "\(phase): The fixed Graph heading must use a 16-point row and 3-point vertical padding")
            if abs(above - below) > 1 || abs(above + below + title.height - 22) > 1,
               let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    let proof = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    proof.name = "Graph heading - \(phase)"
                    add(proof)
                }
            }
        }
        func verifyReadingRoute(_ viewport: NSScrollView, peer: NSScrollView) async throws {
            let originalHeight = viewport.frame.height
            let originalOffset = GitScrollWheelView.offset(in: viewport)
            let baselineChangesHeight = changes.frame.height
            let readingChanges = viewport === changes
            let graphViewport = readingChanges ? peer : viewport
            let region = readingChanges ? "Changes" : "Graph"
            func verifyHeading(_ distance: CGFloat) throws {
                try assertCenteredGraphHeader("\(region) reading at \(distance) points", viewport: graphViewport,
                    visibleChangesHeight: distance == 0 ? nil : baselineChangesHeight + (readingChanges ? distance : -distance))
            }
            XCTAssertEqual(originalOffset, 0, accuracy: 1)
            XCTAssertNotNil(try wheel(viewport, y: -10, x: 50), "Horizontal input belongs to AppKit")
            XCTAssertNotNil(try wheel(viewport, y: -48, flags: .maskCommand))
            XCTAssertNil(try wheel(viewport, y: -48), "A forward wheel must consume split distance")
            for _ in 0..<5 { try await settle() }
            XCTAssertEqual(viewport.frame.height, originalHeight + 48, accuracy: 2)
            XCTAssertEqual(GitScrollWheelView.offset(in: viewport), originalOffset, accuracy: 1)
            try verifyHeading(48)
            XCTAssertNil(try wheel(viewport, y: 24), "Reverse at the top must restore part of the split")
            for _ in 0..<5 { try await settle() }
            XCTAssertEqual(viewport.frame.height, originalHeight + 24, accuracy: 2)
            try verifyHeading(24)
            XCTAssertNil(try wheel(viewport, y: 24))
            for _ in 0..<5 { try await settle() }
            XCTAssertEqual(viewport.frame.height, originalHeight, accuracy: 2)
            XCTAssertTrue(views(host).contains { $0 === peer })
            try verifyHeading(0)
        }
        let branchLabel = String(localized: "Current branch, \("main")", table: "Sidebar")
        let graphLabel = String(localized: "GIT GRAPH", table: "Git")
        let branchFrame = try rowFrame(label: branchLabel)
        let graphTitleFrame = try rowFrame(label: graphLabel)
        XCTAssertEqual(branchFrame.minX, graphTitleFrame.minX, accuracy: 1)
        XCTAssertEqual(branchFrame.height, graphTitleFrame.height, accuracy: 1)
        XCTAssertGreaterThan(branchFrame.minY, changes.convert(changes.bounds, to: nil).maxY)
        let controlsHeight = branchFrame.minY - changes.convert(changes.bounds, to: nil).maxY - 3
        XCTAssertGreaterThan(controlsHeight, 20, "The commit control belongs to the upper body")
        try assertCenteredGraphHeader("Initial layout", viewport: graph)
        try await verifyReadingRoute(changes, peer: graph)
        try await verifyReadingRoute(graph, peer: changes)
        let available = changes.frame.height + controlsHeight + graph.frame.height
        XCTAssertEqual((changes.frame.height + controlsHeight) / available, 0.75, accuracy: 0.02,
                       "The default allocation must favor Changes")
        func resizeHandle() throws -> NSObject {
            let nodes = (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(descendants)
            return try XCTUnwrap(nodes.first {
                attribute($0, "accessibilityIdentifier") as? String == "bailey.git.graph.resize"
            })
        }
        func adjustGraph(_ action: String) async throws {
            let handle = try resizeHandle()
            let selector = NSSelectorFromString(action)
            guard handle.responds(to: selector) else {
                return XCTFail("The resize handle must expose the native adjustable action")
            }
            typealias Action = @convention(c) (AnyObject, Selector) -> Bool
            let perform = unsafeBitCast(handle.method(for: selector), to: Action.self)
            XCTAssertTrue(perform(handle, selector))
            for _ in 0..<5 { try await settle() }
        }
        let defaultChangesHeight = changes.frame.height
        try await adjustGraph("accessibilityPerformIncrement")
        XCTAssertLessThan(changes.frame.height, defaultChangesHeight - 20)
        try assertCenteredGraphHeader("After manual enlargement", viewport: graph)
        try await adjustGraph("accessibilityPerformDecrement")
        XCTAssertEqual(changes.frame.height, defaultChangesHeight, accuracy: 1)
        try assertCenteredGraphHeader("After manual shrink", viewport: graph)
        try await adjustGraph("accessibilityPerformIncrement")
        let reset = try XCTUnwrap(
            (attribute(try resizeHandle(), "accessibilityCustomActions") as? [NSAccessibilityCustomAction])?
                .first { $0.name == String(localized: "Restore Automatic Height", table: "Git") }
        )
        XCTAssertTrue(try XCTUnwrap(reset.handler)())
        for _ in 0..<5 { try await settle() }
        XCTAssertEqual(changes.frame.height, defaultChangesHeight, accuracy: 1)
        try await pressDisclosure(String(localized: "CHANGES", table: "Sidebar"), collapsed: true)
        for _ in 0..<5 { try await settle() }
        XCTAssertLessThan(changes.frame.height, defaultChangesHeight / 2,
                          "Restoring automatic mode must make Changes follow its content again")
        try await pressDisclosure(String(localized: "CHANGES", table: "Sidebar"), collapsed: false)
        for _ in 0..<5 { try await settle() }
        XCTAssertEqual(changes.frame.height, defaultChangesHeight, accuracy: 1)
        XCTAssertTrue(views(host).contains { $0 === graph })
        XCTAssertTrue(views(host).contains { $0 === changes })
        let originalHistoryCount = model.recentCommits.count
        let graphOffset = graph.contentView.bounds.minY
        func scroll(_ viewport: NSScrollView, to offset: CGFloat) async throws {
            viewport.contentView.scroll(to: NSPoint(x: 0, y: offset))
            viewport.reflectScrolledClipView(viewport.contentView)
            for _ in 0..<5 { try await settle() }
        }
        try await scroll(changes, to: 700)
        XCTAssertGreaterThan(changes.contentView.bounds.minY, 500)
        XCTAssertEqual(graph.contentView.bounds.minY, graphOffset, accuracy: 1)
        XCTAssertEqual(model.recentCommits.count, originalHistoryCount,
                       "Scrolling changes must not paginate history")
        try await scroll(changes, to: max(0, (changes.documentView?.frame.height ?? 0) - changes.contentSize.height))
        let lastChange = try XCTUnwrap(model.displayChanges(mode: .list, closed: []).navigation.last)
        let lastFrame = try rowFrame(label: lastChange.row.accessibilityLabel + ", " + lastChange.row.path)
        XCTAssertEqual(lastFrame.minY - changes.contentView.convert(changes.contentView.bounds, to: nil).minY,
                       16, accuracy: 1, "Changes must leave visible space after its last row")
        try assertCenteredGraphHeader("At the end of Changes", viewport: graph)
        let changesOffset = changes.contentView.bounds.minY
        try await scroll(graph, to: 300)
        XCTAssertGreaterThan(graph.contentView.bounds.minY, 200)
        XCTAssertEqual(changes.contentView.bounds.minY, changesOffset, accuracy: 1)
        try await scroll(graph, to: max(0, (graph.documentView?.frame.height ?? 0) - graph.contentSize.height))
        let pageDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while model.recentCommits.count <= originalHistoryCount || model.isLoadingMoreCommits {
            guard .now < pageDeadline else { return XCTFail("The Graph viewport must trigger real history pagination") }
            try await settle()
        }
        while model.hasMoreRecentCommits || model.isLoadingMoreCommits {
            guard .now < pageDeadline else { return XCTFail("The Graph must reach the actual end of history") }
            try await scroll(graph, to: max(0, (graph.documentView?.frame.height ?? 0) - graph.contentSize.height))
        }
        XCTAssertEqual(model.recentCommits.count, 66)
        for _ in 0..<5 { try await settle() }
        try await scroll(graph, to: max(0, (graph.documentView?.frame.height ?? 0) - graph.contentSize.height))
        let graphRowsHeight = CGFloat(model.graphCommits.count) * RecentCommitsView.commitRowHeight(1)
        XCTAssertEqual(try XCTUnwrap(graph.documentView?.frame.height) - graphRowsHeight,
                       16, accuracy: 1, "The real history must have visible trailing space after its last row")
        XCTAssertTrue(graph.contentView.convert(graph.contentView.bounds, to: nil)
            .contains(try rowFrame(label: "Root")), "The last commit must remain fully visible")
        XCTAssertEqual(graph.contentView.bounds.maxY, try XCTUnwrap(graph.documentView?.frame.height),
                       accuracy: 1, "The footer is part of the scrollable content, not a fixed inset")
        XCTAssertEqual(changes.contentView.bounds.minY, changesOffset, accuracy: 1)
        XCTAssertTrue(views(host).contains { $0 === graph })
        XCTAssertTrue(views(host).contains { $0 === changes })

        // A collapsed Graph is a bottom drawer even when Changes is short.
        try await scroll(changes, to: 0)
        try await adjustGraph("accessibilityPerformIncrement")
        try await adjustGraph("accessibilityPerformIncrement")
        let chosenFraction = (changes.frame.height + controlsHeight) / (changes.frame.height + controlsHeight + graph.frame.height)
        let changesLabel = String(localized: "CHANGES", table: "Sidebar")
        try await pressDisclosure(changesLabel, collapsed: true)
        try await pressDisclosure(graphLabel, collapsed: true)
        for height: CGFloat in [780, 560, 900] {
            window.setContentSize(.init(width: 360, height: height))
            for _ in 0..<5 { try await settle() }
            let bottom = host.convert(host.bounds, to: nil).minY
            let title = try rowFrame(label: graphLabel)
            XCTAssertEqual(changes.convert(changes.bounds, to: nil).minY - bottom, 22,
                           accuracy: 1, "Changes must fill the space above the collapsed Graph")
            XCTAssertEqual(title.midY - bottom, 11, accuracy: 1,
                           "The collapsed Graph title must stay at the bottom")
            XCTAssertNil(graphViewport(in: host))
            XCTAssertTrue(wheelHosts().isEmpty, "A manually collapsed Graph has no smart-scroll listener")
            XCTAssertTrue(views(host).contains { $0 === changes })
        }
        try await pressDisclosure(graphLabel, collapsed: false)
        let reopenedDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while graphViewport(in: host) == nil && .now < reopenedDeadline { try await settle() }
        let reopenedGraph = try XCTUnwrap(graphViewport(in: host))
        XCTAssertEqual(wheelHosts().count, 1)
        let reopenedAnchors = views(host).compactMap { ($0 as? GitScrollViewportAnchor)?.enclosingScrollView }
        XCTAssertEqual(reopenedAnchors.count, 2)
        XCTAssertTrue(reopenedAnchors.contains { $0 === reopenedGraph })
        XCTAssertTrue(reopenedAnchors.contains { $0 === changes })
        XCTAssertGreaterThan(reopenedGraph.contentSize.height, 100)
        XCTAssertEqual((changes.frame.height + controlsHeight) / (changes.frame.height + controlsHeight + reopenedGraph.frame.height),
                       chosenFraction, accuracy: 0.02, "Reopening must restore the chosen proportion")
        XCTAssertEqual(reopenedGraph.convert(reopenedGraph.bounds, to: nil).minY,
                       host.convert(host.bounds, to: nil).minY, accuracy: 1)
        XCTAssertTrue(views(host).contains { $0 === changes })
        try await scroll(reopenedGraph, to: 0)
        try await verifyReadingRoute(reopenedGraph, peer: changes)

        let graphHeight = reopenedGraph.frame.height
        try await pressDisclosure(branchLabel, collapsed: true)
        XCTAssertTrue(project.gitChangesCollapsed)
        XCTAssertFalse(project.gitGraphCollapsed)
        XCTAssertTrue(wheelHosts().isEmpty)
        XCTAssertGreaterThan(reopenedGraph.frame.height, graphHeight)
        XCTAssertTrue(project.gitCollapsedSections.contains(.unstaged))
        try await pressDisclosure(graphLabel, collapsed: true)
        XCTAssertTrue(project.gitGraphCollapsed)
        try await pressDisclosure(branchLabel, collapsed: false)
        XCTAssertFalse(project.gitChangesCollapsed)
        XCTAssertEqual(attribute(try button(label: changesLabel), "accessibilityValue") as? String, "Collapsed")
        try await pressDisclosure(graphLabel, collapsed: false)
        XCTAssertFalse(project.gitGraphCollapsed)
        XCTAssertEqual(wheelHosts().count, 1)
    }

    func testLoadedCodeProjectsAndSplitGitPanelsSwitchUnderRealHistoryLoad() async throws {
        try await exerciseLoadedProjects(projectCount: 2, tabCount: 24, historyCount: 3_000)
    }

    func testFourProjectsWithRealLongSourceFilesAndLargeGitHistories() async throws {
        try await exerciseLoadedProjects(projectCount: 4, tabCount: 30, historyCount: 10_000,
                                         earlierCommits: 300, realSources: realSourceFiles())
    }

    func testTwentyProjectsWithTwoHundredMountedSourceEditorsAndRepeatedResourceRelease() async throws {
        guard let duration = ProcessInfo.processInfo.environment["BAILEY_WORKSPACE_LONG_SESSION"] else {
            throw XCTSkip("Set BAILEY_WORKSPACE_LONG_SESSION to 1–60 active minutes for the large workspace stress test")
        }
        let minutes = try XCTUnwrap(Int(duration), "Workspace long-session duration must be in minutes")
        XCTAssertTrue((1...60).contains(minutes))
        guard (1...60).contains(minutes) else { return }
        try await exerciseLoadedProjects(projectCount: 20, tabCount: 10, historyCount: 5_000,
                                         earlierCommits: 500, realSources: realSourceFiles(),
                                         longSessionMinutes: minutes)
    }

    private func realSourceFiles() throws -> [(String, Data)] {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let paths = [
            "Bailey/Git/GitStatusModel.swift", "Bailey/Git/GitPanel.swift",
            "Bailey/Git/DiffTextView.swift", "Bailey/Git/DiffViewerView.swift",
            "Bailey/Git/RecentCommitsView.swift", "Bailey/Editor/FileViewerView.swift",
            "Bailey/Git/DiffEngine.swift", "Bailey/Files/FileTreeModel.swift",
            "Bailey/Editor/MarkdownPreview.swift", "Bailey/Workspace/WorkspaceWindowModel.swift",
            "Bailey/Browser/BrowserView.swift", "Bailey/Editor/NativeCodeTextView.swift",
            "Bailey/Workspace/LocalWorkspaceBackend.swift", "Bailey/UI/WorkspaceDockView.swift",
            "Bailey/Editor/MarkdownDocument.swift"
        ]
        return try paths.map { path -> (String, Data) in
            let url = repository.appendingPathComponent(path)
            let bytes = try Data(contentsOf: url)
            XCTAssertGreaterThan(bytes.filter { $0 == 10 }.count, 1_000)
            return (url.lastPathComponent, bytes)
        }
    }

    private struct VisibleSourceSyntax {
        weak var coordinator: SyntaxHighlightCoordinator?
        let read: @Sendable () async -> TreeSitterClient.Snapshot?

        func isRetired() async -> Bool {
            guard coordinator == nil else { return false }
            return await read() == nil
        }
    }

    private func exerciseLoadedProjects(
        projectCount: Int, tabCount: Int, historyCount: Int,
        earlierCommits: Int = 0, realSources: [(String, Data)] = [], longSessionMinutes: Int? = nil
    ) async throws {
        let longSession = longSessionMinutes != nil
        let hasStagedResources = !realSources.isEmpty
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-LoadedProjects-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        func git(_ args: [String], in root: URL) throws {
            let result = GitCommandExecution.run(args, in: root.path)
            guard result.status == 0 else { throw NSError(domain: "LoadedProjectGit", code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey: "\(root.lastPathComponent): git \(args.joined(separator: " ")): \(result.stderr)"]) }
        }

        func prepareProject(_ projectIndex: Int) throws -> (root: URL, paths: [URL]) {
            let root = base.appendingPathComponent("project-\(projectIndex)")
            let sources = root.appendingPathComponent("Sources")
            let resources = root.appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let stagedResources = root.appendingPathComponent("StagedResources")
            if hasStagedResources {
                try FileManager.default.createDirectory(at: stagedResources, withIntermediateDirectories: true)
            }
            func resourcePath(_ index: Int) -> URL {
                let parent = hasStagedResources && index % 3 == 0 ? stagedResources : resources
                return parent.appendingPathComponent("file-\(index).txt")
            }
            try git(["init", "-q", "-b", "main"], in: root)
            try git(["config", "user.name", "Bailey Loaded Projects"], in: root)
            try git(["config", "user.email", "fixture@invalid"], in: root)
            try git(["config", "commit.gpgsign", "false"], in: root)
            if earlierCommits > 0 {
                var script = ""
                for revision in 0..<earlierCommits {
                    let subject = "History \(revision)"
                    let content = "revision \(revision)\n"
                    script += "commit refs/heads/main\ncommitter Test <test@invalid> \(1_700_000_000 + revision) +0000\n"
                    script += "data \(subject.utf8.count)\n" + subject + "\n"
                    script += "M 100644 inline history.txt\ndata \(content.utf8.count)\n" + content + "\n\n"
                }
                let imported = GitCommandExecution.runData(["fast-import", "--quiet"], in: root.path,
                    timeout: 60, stdin: Data(script.utf8))
                guard imported.status == 0 else {
                    throw NSError(domain: "LoadedProjectGit", code: Int(imported.status),
                        userInfo: [NSLocalizedDescriptionKey: "\(root.lastPathComponent): git fast-import: \(imported.stderr)"])
                }
                try git(["reset", "--hard", "main"], in: root)
            }
            var paths: [URL] = []
            for index in 0..<tabCount {
                let path: URL
                let data: Data
                if !realSources.isEmpty {
                    let fixture = realSources[index % realSources.count]
                    path = sources.appendingPathComponent("\(index)-" + fixture.0)
                    data = fixture.1
                } else {
                    path = sources.appendingPathComponent("Module-\(index).swift")
                    let source = (0..<400).map { function in
                        """
                        func value_\(function)(_ input: Int) -> Int {
                            let adjusted = input + \(projectIndex * tabCount + index)
                            return adjusted * \(function + 1)
                        }

                        """
                    }.joined(separator: "\n")
                    data = Data(source.utf8)
                }
                try data.write(to: path)
                paths.append(path)
            }
            // Exercise real Git paths and status rather than allocating a
            // separate loose blob for each otherwise equivalent tiny file.
            let original = Data("original resource\n".utf8)
            let modified = Data("modified workspace resource\n".utf8)
            for index in 0..<historyCount { try original.write(to: resourcePath(index)) }
            try git(["add", "-A"], in: root)
            try git(["commit", "-qm", "Large real source history"], in: root)
            for index in 0..<historyCount { try modified.write(to: resourcePath(index)) }
            if hasStagedResources { try git(["add", "--", "StagedResources"], in: root) }
            return (root, paths)
        }

        // Fixture failures must be reported before any SwiftUI gesture
        // recognizers exist; fixture IO is not part of the UI measurements.
        let prepared = try (0..<projectCount).map { index in
            try autoreleasepool { try prepareProject(index) }
        }

        let application = WorkspaceApplication()
        let manager = WorkspaceWindowModel(application: application)
        application.register(manager)
        manager.dockLayout.root = .split(DockSplit(
            axis: .horizontal, fraction: 0.37,
            first: .group(DockGroup(items: [.files])),
            second: .split(DockSplit(
                axis: .horizontal, fraction: 0.40 / 0.63,
                first: .group(DockGroup(items: [])),
                second: .group(DockGroup(items: [.git]))
            ))
        ))
        defer { manager.windowClosed() }
        let model = GitStatusModel()
        defer { model.sync(root: "") }
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1250, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            autoreleasepool {
                window.contentView = nil
                window.close()
            }
        }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: model))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)

        func layout() {
            autoreleasepool {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }
        func waitFor(_ label: String = "Native Dock did not settle", _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(25))
            while !condition() && .now < deadline {
                layout()
                try await Task.sleep(for: .milliseconds(20))
            }
            guard condition() else {
                let message = "\(label); commits=\(model.recentCommits.count), refreshing=\(model.isRefreshing), history=\(model.canUseCurrentHistory)"
                XCTFail(message)
                throw NSError(domain: "LoadedProjects", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func views(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views)
        }

        let sessionStarted = ProcessInfo.processInfo.systemUptime
        func memory(_ stage: String, activeSeconds: TimeInterval? = nil) {
            guard longSession else { return }
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            XCTAssertEqual(result, KERN_SUCCESS)
            var heap = malloc_statistics_t()
            malloc_zone_statistics(malloc_default_zone(), &heap)
            var usage = rusage_info_v4()
            let usageResult = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            XCTAssertEqual(usageResult, 0)
            var timebase = mach_timebase_info_data_t()
            XCTAssertEqual(mach_timebase_info(&timebase), KERN_SUCCESS)
            XCTAssertNotEqual(timebase.denom, 0)
            print("WORKSPACE_MEMORY stage=\(stage) pid=\(getpid()) seconds=\(ProcessInfo.processInfo.systemUptime-sessionStarted)"
                + " active_seconds=\(activeSeconds.map { String($0) } ?? "-")"
                + " rss_bytes=\(info.resident_size) rss_peak_bytes=\(info.resident_size_peak)"
                + " footprint_bytes=\(info.phys_footprint) footprint_peak_bytes=\(info.ledger_phys_footprint_peak)"
                + " heap_live_bytes=\(heap.size_in_use) heap_allocated_bytes=\(heap.size_allocated)"
                + " cpu_user_ticks=\(usage.ri_user_time) cpu_system_ticks=\(usage.ri_system_time)"
                + " cpu_timebase=\(timebase.numer)/\(timebase.denom)"
                + " idle_wakeups=\(usage.ri_pkg_idle_wkups) interrupt_wakeups=\(usage.ri_interrupt_wkups)")
        }
        func requireVisibleSyntax(_ file: FileTab, in scroll: NSScrollView,
                                  editedPrefix: String? = nil) async throws -> VisibleSourceSyntax {
            let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
            let storage = file.nativeTextStorage
            let text = storage.string as NSString
            // These real Swift fixtures start with imports; the generated
            // shorter fixtures start with a function. Use the grammar's
            // explicit @include / @keyword.function rather than "any color".
            let offsets: IndexSet
            let capture: String
            if let editedPrefix {
                XCTAssertTrue(storage.string.utf8.starts(with: editedPrefix.utf8))
                offsets = IndexSet(integersIn: 0..<(editedPrefix.utf16.count - 1)) // exclude LF
                capture = "comment"
            } else {
                let token = text.hasPrefix("func ") ? "func" : "import"
                let keyword = text.range(of: "(?m)^" + token + " ", options: .regularExpression)
                let tokenOffset = try XCTUnwrap(keyword.location == NSNotFound ? nil : keyword.location, file.path)
                offsets = IndexSet(integersIn: tokenOffset..<(tokenOffset + token.utf16.count))
                capture = token == "func" ? "keyword.function" : "include"
            }
            let expected = try XCTUnwrap(SyntaxHighlighting.theme[capture])
            try await waitFor("Current Swift viewport did not finish: \(URL(fileURLWithPath: file.path).lastPathComponent)") {
                guard scroll.window === window, !editor.isHiddenOrHasHiddenAncestor,
                      let coordinator = editor.syntaxCoordinator, coordinator.tsClient.currentRevision != nil
                else { return false }
                let visible = editor.syntaxVisibleRanges()
                return offsets.isSubset(of: visible) && visible.isSubset(of: coordinator.valid)
                    && offsets.allSatisfy {
                        (storage.attribute(.foregroundColor, at: $0, effectiveRange: nil) as? NSColor) == expected
                    }
            }
            let coordinator = try XCTUnwrap(editor.syntaxCoordinator)
            let revision = try XCTUnwrap(coordinator.tsClient.currentRevision)
            let read = try XCTUnwrap(coordinator.tsClient.snapshotRead(for: revision))
            let accepted = await read()
            let snapshot = try XCTUnwrap(accepted)
            XCTAssertEqual(snapshot.revision, coordinator.tsClient.currentRevision)
            XCTAssertTrue(snapshot.text.utf8.elementsEqual(storage.string.utf8), "Color must come from this exact source")
            let root = try XCTUnwrap(snapshot.tree.rootNode)
            XCTAssertEqual(root.byteRange.upperBound, UInt32(storage.length * 2))
            return VisibleSourceSyntax(coordinator: coordinator, read: read)
        }

        func requireSyntaxRetirement(_ observation: VisibleSourceSyntax) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !(await observation.isRetired()) {
                guard .now < deadline else {
                    throw NSError(domain: "LoadedProjects", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "An eligible hidden Swift source still owns its coordinator or a readable old native parse"])
                }
                layout()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let cycles = longSession ? 100 : 30
        memory("initial")
        var lastSyntax: VisibleSourceSyntax?
        var qualifiedMounts = 0
        var retiredSyntaxOwners = 0
        var fixtures: [(project: Project, files: [(FileTab, NSScrollView)], root: URL)] = []
        func verifyVisibleParsers() {
            let editors = fixtures.flatMap { $0.files.compactMap { $0.1.documentView as? NativeCodeTextView } }
            let visible = editors.filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(visible.count, 1)
            XCTAssertTrue(visible.allSatisfy { $0.syntaxCoordinator != nil })
            XCTAssertTrue(editors.filter { $0.window == nil || $0.isHiddenOrHasHiddenAncestor }
                .allSatisfy { $0.syntaxCoordinator == nil })
            print("WORKSPACE_PARSERS editors=\(editors.count) active=\(editors.filter { $0.syntaxCoordinator != nil }.count)")
        }
        for (projectIndex, fixture) in prepared.enumerated() {
            let (root, paths) = fixture
            let project = Project(customDirectory: root.path, layout: manager.dockLayout)
            manager.projects.append(project)
            manager.selectProject(id: project.id)
            manager.syncGitStatus(model)
            let expectedRoot = LocalPathScope.physicalPath(root.path)
            try await waitFor {
                model.hasResolvedStatus && !model.isRefreshing && model.canUseCurrentHistory
                    && !model.recentCommits.isEmpty && LocalPathScope.physicalPath(model.repoRoot) == expectedRoot
            }
            if longSession {
                let expectedStaged = (historyCount + 2) / 3
                XCTAssertTrue(model.mergeEntries.isEmpty)
                XCTAssertEqual(model.stagedEntries.count, expectedStaged)
                XCTAssertEqual(model.changedEntries.count, historyCount - expectedStaged)
                print("WORKSPACE_CHANGES project=\(projectIndex) staged=\(model.stagedEntries.count) unstaged=\(model.changedEntries.count)")
                while model.hasMoreRecentCommits {
                    let previous = model.recentCommits.count
                    XCTAssertTrue(model.loadMoreCommits())
                    try await waitFor("Full history must progress") { !model.isRefreshing && !model.isLoadingMoreCommits }
                    guard model.recentCommits.count > previous else {
                        throw NSError(domain: "LoadedProjectHistory", code: 1)
                    }
                    XCTAssertTrue(model.historicalFilesByOID.isEmpty)
                }
                XCTAssertEqual(model.recentCommits.count, earlierCommits + 1)
                print("WORKSPACE_HISTORY project=\(projectIndex) commits=\(model.recentCommits.count)")
            }
            var files: [(FileTab, NSScrollView)] = []
            for path in paths {
                project.openFile(path.path)
                let tab = try XCTUnwrap(project.selectedTab)
                guard case .file(let file) = tab.content else { XCTFail("Expected a real source file"); return }
                try await waitFor {
                    guard let scroll = file.editorView as? NSScrollView else { return false }
                    return scroll.window === window && file.nativeTextStorage.length > 20_000
                }
                let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
                XCTAssertTrue((scroll.documentView as? NSTextView)?.textStorage === file.nativeTextStorage)
                if let previous = lastSyntax {
                    try await requireSyntaxRetirement(previous)
                    retiredSyntaxOwners += 1
                }
                lastSyntax = try await requireVisibleSyntax(file, in: scroll)
                qualifiedMounts += 1
                files.append((file, scroll))
            }
            XCTAssertEqual(project.tabs.count, tabCount)
            fixtures.append((project, files, root))
            verifyVisibleParsers()
            memory("loaded-\(projectIndex + 1)")
        }
        XCTAssertEqual(qualifiedMounts, tabCount * projectCount)
        XCTAssertEqual(retiredSyntaxOwners, qualifiedMounts - 1)
        print("LOADED_PROJECTS_READY projects=\(projectCount) tabs=\(tabCount * projectCount) changes_per_repo=\(historyCount) earlier_commits=\(earlierCommits) actual_source=\(!realSources.isEmpty) syntax_qualified=\(qualifiedMounts) hidden_worker_retirements=\(retiredSyntaxOwners)")
        var lastTimedSyntax: VisibleSourceSyntax?
        func exerciseActiveTurn(_ turn: Int) async throws {
            let started = ProcessInfo.processInfo.systemUptime
            let projectIndex = turn % projectCount
            let fixture = fixtures[projectIndex]
            let (file, scroll) = try XCTUnwrap(fixture.files.last)
            var stage = "mount"
            do {
                manager.selectProject(id: fixture.project.id)
                manager.syncGitStatus(model)
                try await waitFor("Selected native editor did not remount") {
                    file.editorView === scroll && scroll.window === window
                }
                stage = "retire"
                if let previous = lastTimedSyntax {
                    try await requireSyntaxRetirement(previous)
                    lastTimedSyntax = nil
                }
                stage = "initial-color"
                _ = try await requireVisibleSyntax(file, in: scroll)
                let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
                let original = file.nativeTextStorage.string
                let length = file.nativeTextStorage.length
                // A non-empty native glyph, not a blank line terminator.
                let match = (original as NSString).range(of: #"\S"#, options: .regularExpression,
                    range: NSRange(location: length / 2, length: length - length / 2))
                let initial = editor.syntaxVisibleRanges()
                func scrollNativeViewport(to range: NSRange) {
                    editor.scrollRangeToVisible(range)
                    layout()
                    // The offscreen host does not draw newly scrolled lines.
                    // Lay out the real viewport; highlighting still follows the native clip event.
                    editor.textLayoutManager?.textViewportLayoutController.layoutViewport()
                }
                stage = "distant-color"
                let target = try XCTUnwrap(match.location == NSNotFound ? nil : match,
                                            "The real Swift fixture needs a distant visible glyph")
                scrollNativeViewport(to: target)
                try await waitFor("Distant native viewport did not complete: \(target)") {
                    let ranges = editor.syntaxVisibleRanges()
                    return ranges.contains(target.location) && ranges.intersection(initial).isEmpty
                        && editor.syntaxCoordinator?.valid.isSuperset(of: ranges) == true
                }
                stage = "return-to-start"
                scrollNativeViewport(to: NSRange(location: 0, length: 1))
                _ = try await requireVisibleSyntax(file, in: scroll)

                let before = try XCTUnwrap(editor.syntaxCoordinator?.tsClient.currentRevision)
                let selection = editor.selectedRange()
                let prefix = "// 会话 \(turn) 👩🏽‍💻\n"
                let undo = file.documentUndoManager
                let groupsByEvent = undo.groupsByEvent
                undo.groupsByEvent = false
                defer { undo.groupsByEvent = groupsByEvent }
                stage = "edit-color"
                editor.breakUndoCoalescing()
                undo.beginUndoGrouping()
                editor.insertText(prefix, replacementRange: NSRange(location: 0, length: 0))
                editor.breakUndoCoalescing()
                undo.endUndoGrouping()
                _ = try await requireVisibleSyntax(file, in: scroll, editedPrefix: prefix)
                XCTAssertNotEqual(editor.syntaxCoordinator?.tsClient.currentRevision, before)
                stage = "undo-color"
                undo.undo()
                editor.setSelectedRange(selection)
                lastTimedSyntax = try await requireVisibleSyntax(file, in: scroll)
                XCTAssertTrue(file.nativeTextStorage.string.utf8.elementsEqual(original.utf8))
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path)), Data(original.utf8))
                XCTAssertFalse(file.isDirty)
                print("WORKSPACE_ACTIVE turn=\(turn+1) project=\(projectIndex)"
                    + " activity_ms=\((ProcessInfo.processInfo.systemUptime-started)*1000)")
            } catch {
                // Preserve the operative failure before SwiftUI can report an
                // independent recognizer teardown exception (see c51599d6).
                XCTFail("Active turn \(turn+1), project \(projectIndex), \(stage): \(error.localizedDescription)")
                throw error
            }
        }
        if !longSession {
            // Qualify the very same AppKit path without requiring an hour.
            try await exerciseActiveTurn(0)
        }
        // Measure switching separately from disclosure and accessibility enumeration.
        // The exact syntax qualification above is not part of switching latency.
        func setFixtureFolders(folded: Bool) {
            let folders: [(String, GitStatusModel.ChangeSection)] = [("Resources", .unstaged), ("StagedResources", .staged)]
            let keys = model.collapsedFolders
            for (path, section) in folders where keys.contains(section.folderPrefix(in: model.repoRoot) + path) != folded {
                model.toggleChangeFolder(path, section: section)
            }
        }
        for pass in 0..<2 {
            for cycle in 0..<cycles {
                let fixture = fixtures[cycle % projectCount]
                let start = ProcessInfo.processInfo.systemUptime
                manager.selectProject(id: fixture.project.id)
                manager.syncGitStatus(model)
                setFixtureFolders(folded: pass == 1)
                layout()
                XCTAssertEqual(manager.selectedProjectID, fixture.project.id)
                XCTAssertTrue(fixture.files.last?.0.editorView === fixture.files.last?.1)
                XCTAssertTrue(fixture.files.last?.1.window === window)
                print("SWITCH_MATRIX pass=\(pass) cycle=\(cycle) ms=\((ProcessInfo.processInfo.systemUptime-start)*1000) views=\(views(host).count)")
                if cycle.isMultiple(of: 20) {
                    verifyVisibleParsers()
                    memory("switch-\(pass)-\(cycle)")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        for cycle in 0..<cycles {
            let fixture = fixtures[cycle % projectCount]
            let start = ProcessInfo.processInfo.systemUptime
            manager.selectProject(id: fixture.project.id)
            manager.syncGitStatus(model)
            setFixtureFolders(folded: false)
            let selected = ProcessInfo.processInfo.systemUptime
            layout()
            let firstLayout = ProcessInfo.processInfo.systemUptime
            print("LOADED_PROJECT_LAYOUT cycle=\(cycle) state_ms=\((selected-start)*1000) layout_ms=\((firstLayout-selected)*1000)")
            try await waitFor("Project \(cycle) editor was not remounted") {
                fixture.files.last?.0.editorView === fixture.files.last?.1
                    && fixture.files.last?.1.window === window
            }
            try await waitFor("Project \(cycle) Git identity did not resolve") {
                LocalPathScope.physicalPath(model.repoRoot) == LocalPathScope.physicalPath(fixture.root.path)
            }
            layout()
            let shown = ProcessInfo.processInfo.systemUptime
            print("LOADED_PROJECT_SWITCH cycle=\(cycle) state_ms=\((selected-start)*1000) layout_ms=\((firstLayout-selected)*1000) shown_ms=\((shown-start)*1000)")
            XCTAssertEqual(fixture.project.tabs.count, tabCount)
            XCTAssertTrue(fixture.files.last?.0.editorView === fixture.files.last?.1)
            XCTAssertEqual(views(host).compactMap { $0 as? FocusReportingTextView }.count, 1)
            try await waitFor { !model.isRefreshing && model.canUseCurrentHistory && !model.recentCommits.isEmpty }
            let commit = try XCTUnwrap(model.recentCommits.first)
            let scroll = try XCTUnwrap(graphViewport(in: host))
            XCTAssertGreaterThan(scroll.convert(scroll.bounds, to: host).minX, host.bounds.width * 0.75)
            // Exercise the same disclosure binding as the commit row. Keep the
            // native rendering/scroll assertions here; keyboard and pointer
            // activation are covered separately in the interaction tests.
            let scale = CGFloat(PanelTypography.scale(for: AppSettings.shared.panelFontSize))
            let detailHeight = TreeRowStyle.rowHeight(scale)
            let directoryCount = AppSettings.shared.gitViewMode == .tree ? (hasStagedResources ? 3 : 2) : 0
            func graphView() -> TreeKeyboardView? {
                views(host).compactMap { $0 as? TreeKeyboardView }.first { $0.enclosingScrollView === scroll }
            }
            func collapsedGraphHeight() -> CGFloat {
                CGFloat(model.graphCommits.count) * max(36, ceil(38 * scale))
                    + (model.hasMoreRecentCommits ? 1 : 0)
            }
            let headIndex = try XCTUnwrap(model.graphCommits.firstIndex { $0.id == commit.id })
            func graphHeightMatches(extraRows: Int) -> Bool {
                guard !model.isRefreshing, let graph = graphView() else { return false }
                guard let metadata: CGFloat = extraRows == 0 ? 0 : headDetailsHeight(in: scroll, scale: scale, precedingCommits: headIndex) else { return false }
                let expected = collapsedGraphHeight() + CGFloat(extraRows) * detailHeight + metadata
                return abs(graph.bounds.height - expected) < 2
            }
            layout()
            try await waitFor("Collapsed graph did not settle, cycle \(cycle)") { graphHeightMatches(extraRows: 0) }
            let graph = try XCTUnwrap(graphView())
            let beforeHeight = try XCTUnwrap(scroll.documentView?.frame.height)
            let began = ProcessInfo.processInfo.systemUptime
            model.expandedCommitIDs.insert(commit.id)
            layout()
            let mounted = ProcessInfo.processInfo.systemUptime
            try await waitFor("Commit did not expand, cycle \(cycle)") {
                graphHeightMatches(extraRows: historyCount + tabCount + directoryCount)
            }
            print("LOADED_GRAPH_EXPAND cycle=\(cycle) main_layout_ms=\((mounted-began)*1000) shown_ms=\((ProcessInfo.processInfo.systemUptime-began)*1000)")
            XCTAssertTrue(graphView() === graph)
            XCTAssertTrue(model.expandedCommitIDs.contains(commit.id))
            XCTAssertEqual(model.historicalFiles(for: commit)?.count, historyCount + tabCount)
            let collapsing = ProcessInfo.processInfo.systemUptime
            model.expandedCommitIDs.remove(commit.id)
            XCTAssertTrue(model.historicalFilesByOID.isEmpty)
            try await waitFor("Commit did not collapse, cycle \(cycle)") { graphHeightMatches(extraRows: 0) }
            XCTAssertTrue(graphView() === graph)
            XCTAssertEqual(scroll.documentView?.frame.height ?? 0, beforeHeight, accuracy: 2)
            print("LOADED_GRAPH_COLLAPSE cycle=\(cycle) shown_ms=\((ProcessInfo.processInfo.systemUptime-collapsing)*1000)")
            if let last = fixture.project.tabs.last { fixture.project.selectTab(last.id) }
            layout()
            if cycle.isMultiple(of: 20) {
                verifyVisibleParsers()
                memory("disclosure-\(cycle)")
            }
        }
        if let previous = lastSyntax {
            try await requireSyntaxRetirement(previous)
            retiredSyntaxOwners += 1
            lastSyntax = nil
        }
        XCTAssertEqual(retiredSyntaxOwners, qualifiedMounts)

        if let minutes = longSessionMinutes {
            let activeStarted = ProcessInfo.processInfo.systemUptime
            let checkpoints = Set([1, 5, 15, 30, 60, minutes].filter { $0 <= minutes }).sorted()
            var next = 0
            var turns = 0
            var nextActivity = activeStarted
            memory("active-start", activeSeconds: 0)
            while next < checkpoints.count {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= activeStarted + Double(checkpoints[next] * 60) {
                    memory("active-\(checkpoints[next])m", activeSeconds: now-activeStarted)
                    next += 1
                    continue
                }
                if now < nextActivity {
                    let nextSample = activeStarted + Double(checkpoints[next] * 60)
                    try await Task.sleep(for: .seconds(min(nextSample, nextActivity)-now))
                    continue
                }
                // All projects and tabs remain loaded. These repeated turns
                // are not included in the fixed 500-operation timings.
                try await exerciseActiveTurn(turns)
                turns += 1
                nextActivity = now + 15
            }
            XCTAssertGreaterThanOrEqual(turns, min(projectCount, minutes * 4))
            print("WORKSPACE_ACTIVE_DONE seconds=\(ProcessInfo.processInfo.systemUptime-activeStarted) turns=\(turns)")
        }

        for fixture in fixtures {
            for (file, scroll) in fixture.files {
                XCTAssertTrue((scroll.documentView as? NSTextView)?.textStorage === file.nativeTextStorage)
                XCTAssertFalse(file.isDirty)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path)), Data(file.nativeTextStorage.string.utf8))
            }
        }
        memory("before-close")
        final class WeakFileOwner {
            weak var file: FileTab?
            init(_ file: FileTab) { self.file = file }
        }
        let owners = fixtures.flatMap { $0.files.map { WeakFileOwner($0.0) } }
        for fixture in fixtures {
            let oldStorage = fixture.files.map { $0.0.nativeTextStorage }
            manager.close(fixture.project)
            XCTAssertTrue(fixture.project.tabs.isEmpty)
            for (index, (file, scroll)) in fixture.files.enumerated() {
                XCTAssertNil(file.nativeDocument)
                XCTAssertEqual(oldStorage[index].length, 0)
                XCTAssertNil(file.editorCoordinator)
                XCTAssertNil(scroll.documentView)
            }
        }
        fixtures.removeAll()
        XCTAssertTrue(manager.projects.isEmpty)
        manager.syncGitStatus(model)
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
        XCTAssertTrue(model.recentCommits.isEmpty)
        layout()
        try await waitFor("Closed source editor owners remain retained") { owners.allSatisfy { $0.file == nil } }
        if let previous = lastTimedSyntax {
            try await requireSyntaxRetirement(previous)
            lastTimedSyntax = nil
        }
        print("WORKSPACE_RELEASED editors=\(owners.count) initially_qualified_syntax_workers=\(retiredSyntaxOwners)")
        memory("after-close")
        if longSession {
            let settledAt = ContinuousClock.now
            try await Task.sleep(until: settledAt.advanced(by: .seconds(5)), clock: .continuous)
            memory("settled-5s")
            try await Task.sleep(until: settledAt.advanced(by: .seconds(30)), clock: .continuous)
            memory("settled-30s")
            print("WORKSPACE_LONG_SESSION_DONE seconds=\(ProcessInfo.processInfo.systemUptime-sessionStarted) timed_original_ops=\(cycles * 5)")
        }
    }

    func testLargeHistoryFolderUsesViewportRowsAndRetainsScrollHost() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GraphScale-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: root.path)
            guard result.status == 0 else {
                throw NSError(domain: "GraphScale", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
        }
        try initializeGitFixture(in: root, name: "Bailey Graph Scale", email: "graph-scale@example.invalid")
        // Mix the two row heights in a single real history, including
        // commits below a large expanded detail subtree.
        try importGitFixtureHistory(in: root, commits: (0..<15).map { index in
            GitFixtureCommit(message: "Earlier revision \(index)",
                             file: ("seed.txt", Data("revision \(index)".utf8)))
        })
        let count = 4_000
        for index in 0..<count {
            try Data("x".utf8).write(to: folder.appendingPathComponent("file-\(index).txt"))
        }
        try git(["add", "-A"])
        try git(["commit", "-qm", "Large history folder"])
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.dock.select(.git)
        let model = GitStatusModel()
        defer { model.sync(root: "") }
        let config = root.deletingLastPathComponent().appendingPathComponent("Bailey-GraphScale-\(UUID().uuidString).toml")
        defer { try? FileManager.default.removeItem(at: config) }
        let settings = AppSettings(configURL: config)
        settings.gitViewMode = .tree
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 320, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: GitPanel(
            settings: settings, model: model, manager: manager, project: project, sshHost: nil,
            openFile: { _ in }, openDiff: { _, _ in }, openCommitDiff: { _, _ in }
        ))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while !condition() && ContinuousClock.now < deadline {
                layout()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(condition())
        }
        func views(_ root: NSView) -> [NSView] {
            [root] + root.subviews.flatMap(views)
        }
        try await waitFor { !model.isRefreshing && model.canUseCurrentHistory && !model.recentCommits.isEmpty }
        layout()
        let commit = try XCTUnwrap(model.recentCommits.first)
        let scroll = try XCTUnwrap(graphViewport(in: host))
        try await waitFor {
            (scroll.documentView?.frame.height ?? 0) >= CGFloat(model.graphCommits.count) * 38
        }
        let before = try XCTUnwrap(scroll.documentView?.frame.height)
        let start = ContinuousClock.now
        model.expandedCommitIDs.insert(commit.id)
        try await waitFor {
            (scroll.documentView?.frame.height ?? 0) > CGFloat(count * 16)
                && headDetailsHeight(in: scroll, scale: 1) != nil
        }
        let detailsHeight = try XCTUnwrap(headDetailsHeight(in: scroll, scale: 1))
        let elapsed = start.duration(to: .now)
        XCTAssertEqual(model.historicalFiles(for: commit)?.count, count)
        let expandedHeight = try XCTUnwrap(scroll.documentView?.frame.height)
        let nativeViews = views(host).count
        print("GIT_GRAPH_SCALE files=\(count) first_expand=\(elapsed) native_views=\(nativeViews)")
        XCTAssertLessThan(nativeViews, 1_000, "The expanded commit must not mount thousands of offscreen file rows")
        let key = GitStatusModel.historyFolderPrefix(model.repoRoot) + commit.id + ":folder"
        for _ in 0..<2 {
            model.toggleCollapsedFolder(key)
            try await waitFor { (scroll.documentView?.frame.height ?? .infinity) < before + 150 }
            model.toggleCollapsedFolder(key)
            try await waitFor { (scroll.documentView?.frame.height ?? 0) > CGFloat(count * 16) }
        }
        // Content is known: 4,000 files and one directory have one fixed
        // tree-row height, regardless of which rows SwiftUI realizes.
        let expectedHeight = before + CGFloat(count + 1) * TreeRowStyle.rowHeight(1) + detailsHeight
        XCTAssertEqual(expandedHeight, expectedHeight, accuracy: 1)
        XCTAssertTrue(views(host).contains { $0 === scroll })
        for fraction in [0.0, 0.25, 0.75, 1.0, 0.5, 0.0] {
            let offset = max(0, expectedHeight - scroll.contentView.bounds.height) * fraction
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            for _ in 0..<5 {
                layout()
                try await Task.sleep(for: .milliseconds(25))
            }
            let actual = try XCTUnwrap(scroll.documentView?.frame.height)
            print("GIT_GRAPH_EXTENT fraction=\(fraction) expected=\(expectedHeight) actual=\(actual) offset=\(scroll.contentView.bounds.minY)")
            XCTAssertEqual(actual, expectedHeight, accuracy: 1,
                           "Realizing different row types must not change the scroll range")
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 2,
                           "Measuring newly visible rows must not move the scroll position")
        }
        // Exercise the actual native Graph responder, not a model-only cursor.
        let keyboard = try XCTUnwrap(views(host).compactMap { $0 as? TreeKeyboardView }.first {
            $0.enclosingScrollView === scroll
        })
        XCTAssertTrue(window.makeFirstResponder(keyboard))
        for _ in 0..<5 {
            layout()
            try await Task.sleep(for: .milliseconds(25))
        }
        let initialOffset = scroll.contentView.bounds.minY
        let expandedIDs = model.expandedCommitIDs
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(document.isFlipped)
        let graphTop = keyboard.convert(
            NSPoint(x: keyboard.bounds.minX,
                    y: keyboard.isFlipped ? keyboard.bounds.minY : keyboard.bounds.maxY),
            to: document
        ).y
        let commitHeight = CGFloat(38)
        let rowHeight = TreeRowStyle.rowHeight(1)
        let viewportHeight = scroll.documentVisibleRect.height

        func press(_ code: UInt16) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
            XCTAssertTrue(keyboard.onKeyDown(event))
            for _ in 0..<3 {
                layout()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(scroll.documentView?.frame.height ?? 0, expectedHeight, accuracy: 1,
                           "Moving the blue cursor cannot change the native scroll range")
        }

        var expectedOffset = initialOffset
        for index in 0..<32 {
            try await press(125)
            // The cursor starts on the commit, then visits the folder and files.
            // The following row must be completely visible before the next key.
            let nextBottom = graphTop + commitHeight + detailsHeight + CGFloat(index + 2) * rowHeight
            expectedOffset = max(expectedOffset, nextBottom - viewportHeight)
            XCTAssertEqual(scroll.documentVisibleRect.minY, expectedOffset, accuracy: 2,
                           "Down must reserve exactly one following row, without extra scroll")
        }
        XCTAssertGreaterThan(expectedOffset, initialOffset + 100)
        for index in (0..<32).reversed() {
            try await press(126)
            let previousTop = graphTop + (index > 1
                ? commitHeight + detailsHeight + CGFloat(index - 2) * rowHeight : 0)
            expectedOffset = max(0, min(expectedOffset, previousTop))
            XCTAssertEqual(scroll.documentVisibleRect.minY, expectedOffset, accuracy: 2,
                           "Up must reserve one preceding row, without extra scroll")
        }
        XCTAssertEqual(model.expandedCommitIDs, expandedIDs)
        XCTAssertTrue(window.firstResponder === keyboard)
        XCTAssertLessThan(views(host).count, 1_000, "Scrolling must not mount the entire history subtree")
    }

    func testVisibleWorktreeDiffFollowsExternalAppendWhileGitToolIsFolded() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-FoldVisibleDiff-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Visible Diff", email: "diff-fold@invalid")
        let file = root.appendingPathComponent("document.txt")
        let rootPath = LocalPathScope.physicalPath(root.path)
        func lines(_ range: ClosedRange<Int>, name: String) -> String {
            range.map { "\(name) line \($0)\n" }.joined()
        }
        func git(_ args: [String]) throws -> Data {
            let result = GitCommandExecution.runData(args, in: rootPath)
            _ = try XCTUnwrap(result.status == 0 ? true : nil, result.stderr)
            return result.stdout
        }
        try Data(lines(1...10, name: "baseline").utf8).write(to: file)
        _ = try git(["add", "--", "document.txt"])
        _ = try git(["commit", "-qm", "baseline"])
        let initial = lines(1...10, name: "worktree")
        try Data(initial.utf8).write(to: file)
        let porcelain = ["status", "--porcelain=v2", "--branch", "-z"]
        let originalStatus = try git(porcelain)
        XCTAssertTrue(String(decoding: originalStatus, as: UTF8.self).contains("1 .M "))

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        let project = Project(customDirectory: rootPath, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        manager.openDiff(repoRoot: rootPath, path: "document.txt", staged: false,
                         untracked: false, origPath: nil)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .diff(let diff) = tab.content else { return XCTFail("The opened worktree must be a Diff tab") }
        let gitGroup = try XCTUnwrap(project.dock.group(containing: .git))
        let diffGroup = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        XCTAssertNotEqual(gitGroup.id, diffGroup.id)
        XCTAssertTrue(project.dock.root.sideGroups(.right).contains(gitGroup.id))

        let model = manager.git
        // Only the selected Diff's real, independent content watcher may
        // deliver the append. Do not let a Git status watcher mask its failure.
        model.setLocalFileEventsForeground(false)
        manager.syncGitStatus(model)
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 1000, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close(); manager.windowClosed() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: model))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        func editor() -> NSTextView? {
            guard let surface = diff.nativeSurface else { return nil }
            return nativeViews(in: surface).compactMap { $0 as? NSTextView }.first {
                $0.accessibilityIdentifier() == "bailey.diff.worktree" && $0.window === window
                    && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        func waitFor(_ description: String, until ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(12)
            while !ready() {
                guard Date() < deadline else {
                    XCTFail(description)
                    throw WorkspaceError.timedOut
                }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        func layout() { host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        try await waitFor("A verified ten-line Diff is installed in the original Dock pane") {
            layout()
            return editor()?.string == initial && diff.hasLoadedContent && !diff.isLoading
                && model.canUseCurrentStatus && model.changedEntries.map(\.path) == ["document.txt"]
        }
        let originalEditor = try XCTUnwrap(editor())

        let watchedTen = lines(1...10, name: "watched worktree")
        try Data(watchedTen.utf8).write(to: file, options: .atomic)
        try await waitFor("The ordinary visible Diff must already see real external changes") {
            layout()
            return editor() === originalEditor && editor()?.string == watchedTen && !diff.isLoading
        }
        let originalRevision = model.changeEntriesRevision

        project.dock.toggleSide(.right)
        try await waitFor("The Git tool folds independently of the mounted Diff") {
            layout()
            return project.dock.hiddenGroupIDs.contains(gitGroup.id)
                && !project.dock.hiddenGroupIDs.contains(diffGroup.id)
                && editor() === originalEditor && originalEditor.convert(originalEditor.bounds, to: host).intersects(host.bounds)
        }
        let append = lines(11...30, name: "external")
        let external = try await LocalWorkspaceBackend.shared.run(
            argv: ["/usr/bin/tee", "-a", file.path], cwd: root.path,
            env: nil, stdin: Data(append.utf8), timeout: 8)
        XCTAssertEqual(external.status, 0)
        XCTAssertEqual(try git(porcelain), originalStatus, "The Git status row did not change")
        let expected = watchedTen + append
        try await waitFor("Independent local content events must advance the native Diff from 10 to 30 lines") {
            layout()
            return editor() === originalEditor && editor()?.string == expected
                && diff.newContent == expected && !diff.isLoading
        }
        XCTAssertEqual(originalEditor.string.split(separator: "\n").count, 30)
        XCTAssertEqual(model.changeEntriesRevision, originalRevision,
                       "The native Diff updated before another Git list revision")

        model.refresh()
        diff.refreshWhenSelected()
        try await waitFor("Manual refresh keeps the same current Diff even while Git is folded") {
            layout()
            return !model.isRefreshing && !diff.isLoading
                && editor() === originalEditor && editor()?.string == expected
        }
        XCTAssertEqual(model.changeEntriesRevision, originalRevision)
        project.dock.toggleSide(.right)
        try await waitFor("Reopening Git does not rebuild or roll back the already-current Diff") {
            layout()
            return !project.dock.hiddenGroupIDs.contains(gitGroup.id)
                && editor() === originalEditor && editor()?.string == expected
        }
        print("DIFF_FOLDED_GIT_LOCAL_APPEND 10->30 samePorcelain=true sameNativeEditor=true")
    }

    func testEmbeddedGraphAcceptsNativeInputBeforeReflowCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Dock Focus", email: "dock@invalid")
        let fixture = root.appendingPathComponent("input.txt")
        for contents in ["one", "two"] {
            try contents.write(to: fixture, atomically: true, encoding: .utf8)
            for arguments in [["add", "input.txt"], ["commit", "-qm", contents]] {
                let result = GitCommandExecution.run(arguments, in: root.path)
                XCTAssertEqual(result.status, 0, result.stderr)
            }
        }

        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let dock = project.dock
        XCTAssertTrue(dock.compose(.files, with: .git))
        let composition = try XCTUnwrap(dock.composition(containing: .git))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 900, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: manager.git))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        manager.showPanel(.git)
        manager.syncGitStatus(manager.git)

        func keyboard() -> TreeKeyboardView? {
            nativeViews(in: host).compactMap { $0 as? TreeKeyboardView }
                .first { $0.accessibilityIdentifier() == "bailey.git.graph.keyboard" }
        }
        func settle(_ reason: String, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(9))
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            } while .now < deadline
            XCTFail(reason)
            throw WorkspaceError.timedOut
        }
        try await settle("Initial Graph did not mount") {
            manager.git.canUseCurrentHistory && manager.git.recentCommits.count == 2
                && keyboard()?.enclosingScrollView != nil && (keyboard()?.bounds.height ?? 0) > 80
        }
        let original = try XCTUnwrap(keyboard())
        let graph = try XCTUnwrap(original.enclosingScrollView)
        let older = try XCTUnwrap(manager.git.recentCommits.last)
        XCTAssertEqual(older.subject, "one")
        manager.showPanel(.files)
        XCTAssertTrue(manager.setDockMemberCollapsed(.git, in: composition.id, collapsed: true, project: project))
        try await settle("Folded graph did not park outside its pane") {
            !graph.convert(graph.bounds, to: host).intersects(host.bounds)
        }
        XCTAssertFalse(dock.isMemberVisible(.git))
        let filesTree = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? TreeKeyboardView }.first {
            $0 !== original && !$0.visibleRect.isEmpty && !$0.isHiddenOrHasHiddenAncestor
        })
        XCTAssertTrue(window.makeFirstResponder(filesTree))

        // The offscreen window never acquires desktop key status. Drive the
        // production presentation and the same native handoff separately;
        // the real desktop regression covers the app's key-window authority.
        manager.showPanel(.git)
        XCTAssertTrue(dock.isMemberVisible(.git))
        XCTAssertTrue(original.visibleRect.isEmpty, "SwiftUI has not returned the native tree to its visible position")
        XCTAssertFalse(original.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(window.makeFirstResponder(original))
        XCTAssertTrue(window.firstResponder === original)
        try await settle("The original native owner did not return to the visible layout") {
            !original.visibleRect.isEmpty && keyboard() === original
        }
        XCTAssertTrue(window.firstResponder === original, "The pending workspace layout must not replace or steal input")

        func press(_ text: String, keyCode: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: keyCode
            ))
            let responder = try XCTUnwrap(window.firstResponder)
            XCTAssertTrue(responder === original)
            responder.keyDown(with: event)
        }
        try press("\u{F701}", keyCode: 125)
        try press(" ", keyCode: 49)
        try await settle("Down and Space did not load the original commit") {
            guard case .loaded(let files) = manager.git.historicalFilesByOID[older.hash] else { return false }
            return files.map(\.path) == ["input.txt"]
        }
        XCTAssertTrue(window.firstResponder === original)

        let axStatus = await Task.detached {
            var values: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                                                 kAXWindowsAttribute as CFString, &values).rawValue
        }.value
        XCTAssertEqual(axStatus, AXError.success.rawValue)
        func attribute(_ node: NSObject, _ name: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(name)) else { return nil }
            return node.value(forKey: name)
        }
        func find(from node: NSObject, matching matches: (NSObject) -> Bool) -> NSObject? {
            if matches(node) { return node }
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            for child in children {
                if let found = find(from: child, matching: matches) { return found }
            }
            return nil
        }
        try await settle("The original commit did not expose its expanded accessibility state") {
            find(from: host) {
                attribute($0, "accessibilityLabel") as? String == "one"
                    && attribute($0, "accessibilityValue") as? String == String(localized: "Expanded", table: "Git")
            } != nil
        }
        try press("\u{F703}", keyCode: 124)
        try await settle("Right did not scroll the old commit's file into the real viewport") {
            guard let row = find(from: host, matching: {
                attribute($0, "accessibilityIdentifier") as? String == "bailey.git.history.file"
                    && (attribute($0, "accessibilityLabel") as? String)?.hasSuffix(", input.txt") == true
            }), let frame = (attribute(row, "accessibilityFrame") as? NSValue)?.rectValue else { return false }
            let viewport = window.convertToScreen(graph.convert(graph.bounds, to: nil))
            return frame.intersection(viewport).height > 4
        }
        XCTAssertTrue(window.firstResponder === original)

        try press("\u{F700}", keyCode: 126)
        original.selectAll(nil)
        try press("\u{F703}", keyCode: 124)
        let commits = manager.git.recentCommits
        let heads = Set(commits.map(\.id))
        try await settle("Right must open all selected commits and load their real details") {
            manager.git.expandedCommitIDs == heads
                && commits.allSatisfy { manager.git.historicalFiles(for: $0)?.map(\.path) == ["input.txt"] }
        }
        try press("\u{F702}", keyCode: 123)
        try await settle("Left must fold the same selection and release the details") {
            manager.git.expandedCommitIDs.isEmpty && manager.git.historicalFilesByOID.isEmpty
                && find(from: host) { attribute($0, "accessibilityIdentifier") as? String == "bailey.git.history.file" } == nil
        }
        XCTAssertTrue(window.firstResponder === original)
    }

    func testFoldedGitPanelRetainsNativeGraphWithoutStartingSSHPolls() async throws {
        try await verifyFoldedGitPanel(embedded: false)
    }

    func testEmbeddedGitMountsOnlyWhenShownAndRetainsItsGraphWhileFolded() async throws {
        try await verifyFoldedGitPanel(embedded: true)
    }

    private func verifyFoldedGitPanel(embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-FoldSSHPoll-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Git Fold", email: "fold@invalid")
        let file = root.appendingPathComponent("source.swift")
        try Data("let value = 0\n".utf8).write(to: file)
        for args in [["add", "source.swift"], ["commit", "-qm", "baseline"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            _ = try XCTUnwrap(result.status == 0 ? true : nil, result.stderr)
        }

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.dock.select(.git)
        let dock = project.dock
        if embedded { XCTAssertTrue(dock.compose(.files, with: .git)) }
        let group = try XCTUnwrap(dock.group(containing: .git))
        let composition = dock.composition(containing: .git)
        if embedded {
            XCTAssertNotNil(composition)
            let remote = GitCommandExecution.run(["remote", "add", "fixture-origin", root.appendingPathComponent("origin.git").path],
                                                  in: root.path)
            XCTAssertEqual(remote.status, 0, remote.stderr)
            project.gitGraphCollapsed = true
            project.openFile(file.path, inGroup: group.id)
            let fileTab = try XCTUnwrap(project.selectedTab)
            XCTAssertEqual(dock.root.group(id: group.id)?.selected, .tab(fileTab.id))
            XCTAssertFalse(dock.isMemberVisible(.git))
        } else {
            XCTAssertTrue(dock.root.sideGroups(.right).contains(group.id))
        }
        func setFolded(_ folded: Bool) {
            if let composition {
                XCTAssertTrue(manager.setDockMemberCollapsed(.git, in: composition.id,
                                                              collapsed: folded, project: project))
            } else {
                dock.toggleSide(.right)
            }
            XCTAssertEqual(!dock.isMemberVisible(.git), folded)
        }

        let backend = DiscardRemoteWorkspaceFixture()
        let model = manager.git
        model.sync(root: root.path, backend: backend, scope: "ssh:dock-poll",
                   panelIdentity: project.panelContext.identity)
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 900, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close(); manager.windowClosed() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: model))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        func waitFor(_ description: String, until ready: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(12)
            while !(await ready()) {
                guard Date() < deadline else {
                    XCTFail(description)
                    throw WorkspaceError.timedOut
                }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        func layout() { host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func coreReads() async -> Int {
            await backend.commands.filter { $0.contains("'--show-toplevel'") }.count
        }
        func remoteURLReads() async -> Int {
            await backend.commands.filter { $0.hasPrefix("git remote -v ") }.count
        }
        if embedded {
            try await waitFor("The repository must be verified before revealing its hidden Git pane") {
                layout()
                return model.canUseCurrentHistory && !model.isRefreshing && model.remotes == ["fixture-origin"]
            }
            XCTAssertNil(graphViewport(in: host), "A never-shown embedded tool must not mount its Graph")
            let readsBefore = await remoteURLReads()
            XCTAssertEqual(readsBefore, 0)
            manager.showPanel(.git)
        }
        if embedded {
            try await waitFor("The tab reveals Git without opening its collapsed Graph") {
                layout()
                return dock.isMemberVisible(.git) && host.subviews.count > 0
            }
            // Allow scheduled view tasks to run in the hosted AppKit view.
            await Task.yield()
            XCTAssertNil(graphViewport(in: host))
            let whileGraphClosed = await remoteURLReads()
            XCTAssertEqual(whileGraphClosed, 0)
            project.gitGraphCollapsed = false
        }
        try await waitFor("The real Dock must mount the verified Git Graph") {
            layout()
            return model.canUseCurrentHistory && !model.isRefreshing && graphViewport(in: host) != nil
        }
        let graph = try XCTUnwrap(graphViewport(in: host))
        XCTAssertTrue(graph.convert(graph.bounds, to: host).intersects(host.bounds))
        if embedded {
            try await waitFor("A visible Git Graph reads the URLs for its verified remote names") {
                await remoteURLReads() == 1
            }
        }
        // Only this isolated test process becomes logically active; do not make
        // its offscreen test window key or activate the running user app.
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)

        try Data("let value = 1\n".utf8).write(to: file)
        try await waitFor("Visible SSH polling must see an external Git change") {
            model.changedEntries.map(\.path) == ["source.swift"] && !model.isRefreshing
                && model.changeLineCounts(in: .unstaged) != nil
        }
        if embedded {
            // Run a full visible poll before folding so the initial local URL
            // lookup can publish. Folding an in-flight read should cancel it.
            setFolded(true)
            try await waitFor("Toggling the composition parks the existing Graph") {
                layout()
                return !graph.convert(graph.bounds, to: host).intersects(host.bounds)
            }
            setFolded(false)
            try await waitFor("The existing Graph returns before repository state changes") {
                layout()
                return graphViewport(in: host) === graph
                    && graph.convert(graph.bounds, to: host).intersects(host.bounds)
            }
            let readsAfterFold = await remoteURLReads()
            XCTAssertEqual(readsAfterFold, 1, "Presentation alone must not repeat a verified URL lookup")
        }
        setFolded(true)
        try await waitFor("Folding must park the original native Graph outside the pane") {
            layout()
            return !dock.isMemberVisible(.git) && graph.isDescendant(of: host)
                && !graph.convert(graph.bounds, to: host).intersects(host.bounds)
        }
        let queriesBeforeFold = await coreReads()
        let staged = GitCommandExecution.run(["add", "source.swift"], in: root.path)
        XCTAssertEqual(staged.status, 0, staged.stderr)
        // Real five-second panel task, not a cancelled stand-alone polling task.
        try await Task.sleep(for: .milliseconds(5_600))
        let queriesWhileFolded = await coreReads()
        XCTAssertEqual(queriesWhileFolded, queriesBeforeFold, "A parked SSH Git pane must not launch a new core query")
        XCTAssertTrue(model.stagedEntries.isEmpty, "A hidden panel did not request the new index")
        print("GIT_DOCK_HIDDEN_SSH_CORES \(queriesWhileFolded - queriesBeforeFold)")

        let statisticsBefore = await backend.commands.filter { $0.contains("--numstat") }.count
        XCTAssertGreaterThan(statisticsBefore, 0, "The open native pane drew real change statistics")
        model.refresh()
        try await waitFor("Explicit Git refresh still works while folded") {
            model.stagedEntries.map(\.path) == ["source.swift"] && !model.isRefreshing
        }
        let statisticsWhileFolded = await backend.commands.filter { $0.contains("--numstat") }.count
        XCTAssertEqual(statisticsWhileFolded, statisticsBefore, "An explicit core refresh must not draw hidden statistics")
        let committed = GitCommandExecution.run(["commit", "-qm", "external while folded"], in: root.path)
        XCTAssertEqual(committed.status, 0, committed.stderr)

        setFolded(false)
        try await waitFor("Unfolding must read external state on the resumed SSH schedule") {
            layout()
            return graphViewport(in: host) === graph
                && graph.convert(graph.bounds, to: host).intersects(host.bounds)
                && model.stagedEntries.isEmpty
                && model.recentCommits.first?.subject == "external while folded" && !model.isRefreshing
        }
        if embedded {
            project.gitGraphCollapsed = true
            await backend.setRefSnapshotUnavailable(true)
            model.refresh()
            try await waitFor("A failed reference refresh makes the current URLs unavailable") {
                layout()
                return model.canUseCurrentStatus && !model.canUseCurrentReferences
                    && model.detailError != nil && !model.isRefreshing
            }
            let changedURL = root.appendingPathComponent("reverified-origin.git").path
            let changed = GitCommandExecution.run(["remote", "set-url", "fixture-origin", changedURL], in: root.path)
            XCTAssertEqual(changed.status, 0, changed.stderr)
            let readsWhileUnverified = await remoteURLReads()
            await backend.setRefSnapshotUnavailable(false)
            model.refresh()
            try await waitFor("References can recover while the Graph is collapsed") {
                layout()
                return model.canUseCurrentReferences && model.remotes == ["fixture-origin"] && !model.isRefreshing
            }
            let readsBeforeReopen = await remoteURLReads()
            XCTAssertEqual(readsBeforeReopen, readsWhileUnverified)
            project.gitGraphCollapsed = false
            try await waitFor("Reverified remote names must reload rather than reuse untrusted URLs") {
                layout()
                return await remoteURLReads() == readsBeforeReopen + 1
            }
        } else {
            let reads = await remoteURLReads()
            XCTAssertEqual(reads, 0, "Without configured remotes the Graph has no URLs to read")
        }
    }

    func testStackedGitRetainsItsNativeGraphThroughResizeAndFold() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitCompositionWidth-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try initializeGitFixture(in: directory, name: "Dock Width", email: "dock-width@invalid")
        let committed = GitCommandExecution.run(["commit", "--allow-empty", "-qm", "Dock width"], in: directory.path)
        XCTAssertEqual(committed.status, 0, committed.stderr)

        let manager = WorkspaceApplication().makeWindow()
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let dock = project.dock
        dock.select(.git)
        XCTAssertTrue(dock.compose(.files, with: .git))
        let composition = try XCTUnwrap(dock.composition(containing: .git))
        let empty = try XCTUnwrap(dock.root.groups.first(where: \.isVacant))
        XCTAssertTrue(project.movePanels(composition.item, into: empty.id))
        XCTAssertTrue(dock.setCompositionFraction(0.63, for: composition.id))
        XCTAssertEqual(dock.root.groups.count, 1)

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1000, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close(); manager.windowClosed() }
        let model = manager.git
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: model))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        manager.syncGitStatus(model)

        func liveGraph(width range: ClosedRange<CGFloat>) async throws -> NSScrollView {
            let deadline = Date().addingTimeInterval(12)
            while Date() < deadline {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if let graph = graphViewport(in: host), graph.isDescendant(of: host),
                   range.contains(graph.convert(graph.bounds, to: host).width) { return graph }
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTFail("Git Graph must render inside its live allocated width \(range)")
            throw WorkspaceError.timedOut
        }

        let graph = try await liveGraph(width: 960...1001)
        let fraction = try XCTUnwrap(dock.composition(containing: .git)).fraction
        let originalWidth = graph.bounds.width
        window.setContentSize(NSSize(width: 240, height: 640))
        let stacked = try await liveGraph(width: 210...241)
        XCTAssertTrue(stacked === graph)
        XCTAssertEqual(dock.composition(containing: .git)?.fraction, fraction)

        window.setContentSize(NSSize(width: 1000, height: 640))
        let restored = try await liveGraph(width: (originalWidth - 2)...(originalWidth + 2))
        XCTAssertTrue(restored === graph, "Reflow must not rebuild the native Graph")
        XCTAssertTrue(manager.setDockMemberCollapsed(.files, in: composition.id, collapsed: true, project: project))
        let expanded = try await liveGraph(width: 960...1001)
        XCTAssertTrue(expanded === graph, "Folding a neighboring panel keeps the same Graph")
        XCTAssertTrue(manager.setDockMemberCollapsed(.files, in: composition.id, collapsed: false, project: project))
        let reopened = try await liveGraph(width: (originalWidth - 2)...(originalWidth + 2))
        XCTAssertTrue(reopened === graph)
        XCTAssertEqual(dock.composition(containing: .git)?.fraction, fraction)
    }

    func testRealDockConstrainsGitScrollWidthToItsAllocatedPane() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitDockWidth-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: root.path)
            guard result.status == 0 else {
                throw NSError(domain: "GitDockWidth", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try git(["init", "-q", "-b", "main"])
        try git(["config", "user.name", "Bailey Width Test"])
        try git(["config", "user.email", "width@example.invalid"])
        try git(["config", "commit.gpgsign", "false"])
        try "hello\n".write(to: root.appendingPathComponent("file.txt"),
                            atomically: true, encoding: .utf8)
        try git(["add", "file.txt"])
        try git(["commit", "-qm", "a real commit"])

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.dock.select(.git)
        let model = GitStatusModel()

        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: model))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)

        let deadline = Date().addingTimeInterval(12)
        while !model.isRepo || !model.hasResolvedStatus || model.isRefreshing {
            guard Date() < deadline else {
                XCTFail("The real Dock did not resolve its isolated Git repository")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        func checkWidth(expected: CGFloat? = nil) throws {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let graph = try XCTUnwrap(graphViewport(in: host), "Cannot locate Graph's native scroll viewport")
            let changes = try XCTUnwrap(changesViewport(in: host, above: graph))
            let scroll = (graph, graph.convert(graph.bounds, to: host))
            XCTAssertEqual(changes.frame.width, graph.frame.width, accuracy: 2)
            XCTAssertGreaterThan(scroll.1.minX, host.bounds.width * 0.65)
            XCTAssertGreaterThan(scroll.1.height, 140)
            let width = host.bounds.width
            print("GIT_DOCK_SCROLL_FRAME \(scroll.1) host=\(host.bounds)")
            XCTAssertGreaterThan(scroll.1.width, 100)
            XCTAssertLessThanOrEqual(scroll.1.maxX, width + 2,
                "Git scroll must never leave its real Dock pane")
            XCTAssertLessThanOrEqual(scroll.1.width, width * 0.35,
                "The Git group occupies a fraction of the window, not all of it")
            if let documentWidth = scroll.0.documentView?.frame.width {
                XCTAssertLessThanOrEqual(documentWidth, scroll.1.width + 2,
                    "The inner Git Graph must not use the entire window width")
            }
            if let expected {
                XCTAssertEqual(scroll.1.width, expected, accuracy: 4,
                    "The Git panel must match its allocated Dock width")
            }
        }
        try checkWidth(expected: 216)
        for width in [700.0, 1_200.0, 1_380.0, 900.0] {
            window.setContentSize(NSSize(width: width, height: 600))
            try await Task.sleep(for: .milliseconds(50))
            try checkWidth(expected: width * 0.24)
        }
        guard case .split(let outer) = project.dock.root,
              case .split(let inner) = outer.second else {
            XCTFail("The standard Dock must expose an actual right-side split")
            return
        }
        let available = window.contentView!.bounds.width * 0.76 - 2
        manager.resizeDock(inner.id, to: 1 - 150 / available)
        try await Task.sleep(for: .milliseconds(100))
        try checkWidth(expected: 150)
        func attachSnapshot(_ name: String) throws {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try attachSnapshot("Real Dock Git panel at 150pt")
        manager.resizeDock(inner.id, to: 0.52 / 0.76)
        try await Task.sleep(for: .milliseconds(100))
        try checkWidth(expected: 216)

        // Exceptionally long Unicode names must not expand the narrow sidebar.
        let filename = String(repeating: "中文 🧪", count: 16) + ".txt"
        try "unicode payload\n".write(to: root.appendingPathComponent(filename),
                                      atomically: true, encoding: .utf8)
        try git(["add", "--", filename])
        model.refresh()
        let updated = Date().addingTimeInterval(8)
        while model.stagedEntries.count == 0 || model.isRefreshing {
            guard Date() < updated else {
                XCTFail("The real Git panel did not refresh its staged Unicode path")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        try checkWidth(expected: 216)
        try attachSnapshot("Real Dock Git panel with long Unicode filename")

        // The original blank-Graph bug needs to be exercised in the real Dock,
        // not only in the separately mounted GitPanel.
        let oldHead = try git(["rev-parse", "HEAD"])
        try git(["reset", "--hard", "HEAD"])
        let unicodeURL = root.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: unicodeURL.path) {
            try FileManager.default.removeItem(at: unicodeURL)
        }
        try importGitFixtureHistory(in: root, commits: (0..<202).map {
            GitFixtureCommit(message: "dock-history-\($0)")
        }, parent: oldHead)
        model.refresh()
        let historyDeadline = Date().addingTimeInterval(15)
        while model.recentCommits.count < 30 || model.isRefreshing {
            guard Date() < historyDeadline else {
                XCTFail("The full Dock did not load its expanded 203-commit history")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let scrolling = try XCTUnwrap(graphViewport(in: host))
        let initialHistoryCount = model.recentCommits.count
        let rowHeight = RecentCommitsView.commitRowHeight(CGFloat(PanelTypography.scale(for: AppSettings.shared.panelFontSize)))
        while (scrolling.documentView?.frame.height ?? 0) < CGFloat(initialHistoryCount) * rowHeight,
              Date() < historyDeadline {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        XCTAssertEqual(initialHistoryCount, 30, "An offscreen pagination sentinel must not load another page")
        let initialDocumentHeight = scrolling.documentView?.frame.height ?? 0
        XCTAssertGreaterThan(initialDocumentHeight, 900,
                             "The real Dock must lay out a long, scrollable Git Graph")
        scrolling.contentView.scroll(to: NSPoint(x: 0, y: 155))
        scrolling.reflectScrolledClipView(scrolling.contentView)
        let paginationOffset = scrolling.contentView.bounds.minY
        XCTAssertGreaterThan(paginationOffset, 50)
        var priorCount = initialHistoryCount
        for page in 1...6 {
            XCTAssertTrue(model.hasMoreRecentCommits)
            // Check real viewport-triggered pagination as well as the model's
            // append path. The last page is requested only by scrolling.
            let expectedOffset: CGFloat
            if page == 6 {
                let bottom = max(0, (scrolling.documentView?.frame.height ?? 0) - scrolling.contentSize.height)
                scrolling.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                scrolling.reflectScrolledClipView(scrolling.contentView)
                expectedOffset = scrolling.contentView.bounds.minY
            } else {
                XCTAssertTrue(model.loadMoreCommits())
                expectedOffset = paginationOffset
            }
            let pageDeadline = Date().addingTimeInterval(15)
            while model.recentCommits.count <= priorCount || model.isLoadingMoreCommits
                    || (scrolling.documentView?.frame.height ?? 0) < CGFloat(model.recentCommits.count) * rowHeight {
                guard Date() < pageDeadline else {
                    XCTFail("Real Git Graph pagination did not finish page \(page): count=\(model.recentCommits.count), loading=\(model.isLoadingMoreCommits), refreshing=\(model.isRefreshing), more=\(model.hasMoreRecentCommits), offset=\(scrolling.contentView.bounds.minY), visible=\(scrolling.contentView.bounds.height), document=\(scrolling.documentView?.frame.height ?? 0)")
                    return
                }
                try await Task.sleep(for: .milliseconds(40))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertGreaterThan(model.recentCommits.count, priorCount)
            XCTAssertEqual(scrolling.contentView.bounds.minY, expectedOffset, accuracy: 6,
                           "Appending history page \(page) must not jump the visible Git Graph")
            priorCount = model.recentCommits.count
        }
        XCTAssertEqual(model.recentCommits.count, 203)
        XCTAssertFalse(model.hasMoreRecentCommits)
        print("GIT_DOCK_PAGINATION_OFFSETS before=\(paginationOffset) after=\(scrolling.contentView.bounds.minY) count=\(model.recentCommits.count)")
        let expandedHeight = scrolling.documentView?.frame.height ?? 0
        XCTAssertGreaterThan(expandedHeight, initialDocumentHeight + 200)
        scrolling.contentView.scroll(to: NSPoint(x: 0, y: expandedHeight - 100))
        scrolling.reflectScrolledClipView(scrolling.contentView)
        window.displayIfNeeded()
        try git(["update-ref", "refs/heads/main", oldHead])
        model.refresh()
        let shrinkDeadline = Date().addingTimeInterval(20)
        while model.recentCommits.count != 1 || model.isRefreshing
                || (scrolling.documentView?.frame.height ?? .infinity) > 900 {
            guard Date() < shrinkDeadline else {
                XCTFail("The offscreen history kept an obsolete Git Graph height in the real Dock")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        XCTAssertEqual(model.graphCommits.count, 1)
        let liveScroll = try XCTUnwrap(graphViewport(in: host))
        XCTAssertTrue(liveScroll === scrolling,
                      "History replacement must not destroy the real Dock scroll host")
        let finalHeight = liveScroll.documentView?.frame.height ?? 0
        let maxOffset = max(0, finalHeight - liveScroll.contentView.bounds.height)
        XCTAssertLessThanOrEqual(liveScroll.contentView.bounds.minY, maxOffset + 1)
        try checkWidth(expected: 216)
        liveScroll.contentView.scroll(to: .zero)
        liveScroll.reflectScrolledClipView(liveScroll.contentView)
        try attachSnapshot("Real Dock Git Graph after deep-scroll history rewrite")
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let background = try XCTUnwrap(bitmap.colorAt(
            x: bitmap.pixelsWide - 12, y: bitmap.pixelsHigh - 30
        )?.usingColorSpace(.deviceRGB))
        let sx = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let sy = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        let clip = liveScroll.contentView
        let rect = host.convert(clip.bounds, from: clip)
        let top = host.isFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY
        let firstY = max(0, Int((top * sy).rounded(.up)))
        let lastY = min(bitmap.pixelsHigh, Int(((top + min(rowHeight, rect.height)) * sy).rounded(.down)))
        let firstX = max(0, Int((rect.minX - host.bounds.minX + 20) * sx))
        let lastX = min(bitmap.pixelsWide, Int((rect.maxX - host.bounds.minX - 10) * sx))
        guard firstY < lastY, firstX < lastX else {
            XCTFail("The real Dock Graph has no visible commit-row region")
            return
        }
        var commitPixels = 0
        for y in firstY..<lastY {
            for x in firstX..<lastX {
                guard let rgb = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                else { continue }
                if max(abs(rgb.redComponent - background.redComponent),
                       max(abs(rgb.greenComponent - background.greenComponent),
                           abs(rgb.blueComponent - background.blueComponent))) > 0.2 {
                    commitPixels += 1
                }
            }
        }
        print("GIT_DOCK_COMMIT_ROW_PIXELS \(commitPixels)")
        XCTAssertGreaterThan(commitPixels, 80,
            "The rewritten HEAD commit must paint in the real Dock, not leave an empty Graph")
    }

    func testDenseGraphSurvivesThemeFontModeAndViewportMatrix() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitGraphMatrix-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitGraphMatrix-" + UUID().uuidString + ".toml")
        defer { try? FileManager.default.removeItem(at: config) }

        @discardableResult
        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: repository.path)
            guard result.status == 0 else {
                throw NSError(domain: "GitGraphMatrix", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Bailey Graph Matrix"])
        _ = try git(["config", "user.email", "matrix@example.invalid"])
        _ = try git(["config", "commit.gpgsign", "false"])
        try "base\n".write(to: repository.appendingPathComponent("base.txt"),
                           atomically: true, encoding: .utf8)
        _ = try git(["add", "base.txt"])
        _ = try git(["commit", "-qm", "Dense graph base"])
        let base = try git(["rev-parse", "HEAD"])
        let tree = try git(["rev-parse", "HEAD^{tree}"])
        for index in 0..<20 {
            let tip = try git(["commit-tree", tree, "-p", base, "-m", "Dense topic \(index)"])
            _ = try git(["update-ref", "refs/heads/topic-\(index)", tip])
        }
        var current = base
        for index in 0..<4 {
            current = try git(["commit-tree", tree, "-p", current, "-m", "Dense main \(index)"])
        }
        _ = try git(["update-ref", "refs/heads/main", current])
        _ = try git(["update-ref",
                     "refs/heads/超长图谱-" + String(repeating: "分支", count: 18),
                     try git(["rev-parse", "refs/heads/topic-0"])])
        _ = try git(["tag", "-a", "图谱-tag", "-m", "tag decoration",
                     try git(["rev-parse", "refs/heads/topic-1"])])
        let filename = "嵌套/" + String(repeating: "中🧪", count: 15) + ".txt"
        let stagedFile = repository.appendingPathComponent(filename)
        try FileManager.default.createDirectory(at: stagedFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try "Unicode staged change\n".write(
            to: stagedFile, atomically: true, encoding: .utf8
        )
        _ = try git(["add", "--", filename])

        let settings = AppSettings(configURL: config)
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        let project = Project(customDirectory: repository.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.dock.select(.git)
        let model = GitStatusModel()
        func panel(scale: CGFloat, dark: Bool) -> some View {
            GitPanel(settings: settings, model: model, manager: manager, project: project,
                     sshHost: nil, openFile: { _ in }, openDiff: { _, _ in },
                     openCommitDiff: { _, _ in })
                .environment(\.panelFontScale, scale)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(Color(nsColor: Theme.terminal(dark: dark).backgroundNSColor))
        }
        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 900),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: panel(scale: 1, dark: true))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)

        let deadline = Date().addingTimeInterval(20)
        while !model.hasResolvedStatus || model.isRefreshing
                || model.recentCommits.count < 25 || model.stagedEntries.count != 1 {
            guard Date() < deadline else {
                XCTFail("Real Git Graph must load its 25 commits and Unicode staged change")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        let graph = CommitGraphLayout(commits: model.graphCommits)
        XCTAssertGreaterThanOrEqual(graph.laneCount, 13,
                                    "This fixture must actually exercise densely packed lanes")
        let axStatus = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(
                AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                kAXWindowsAttribute as CFString, &windows
            ).rawValue
        }.value
        XCTAssertEqual(axStatus, AXError.success.rawValue)

        func attribute(_ node: NSObject, _ key: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(key)) else { return nil }
            return node.value(forKey: key)
        }
        func descendants(_ node: NSObject) -> [NSObject] {
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return [node] + children.flatMap(descendants)
        }
        var combinations = 0
        var heightByFont: [Double: CGFloat] = [:]
        var darkBackground: NSColor?
        for fontSize in [9.0, 14.0, 18.0] {
            settings.panelFontSize = fontSize
            for mode in [GitViewMode.tree, .list] {
                settings.gitViewMode = mode
                let rows = model.displayChanges(mode: mode, closed: [])
                XCTAssertEqual(rows.stagedRows.count, mode == .tree ? 2 : 1,
                               "Tree mode must actually render a folder above the Unicode file")
                for dark in [true, false] {
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.rootView = panel(
                        scale: CGFloat(PanelTypography.scale(for: fontSize)), dark: dark
                    )
                    var stableScroll: NSScrollView?
                    for size in [
                        NSSize(width: 120, height: 280),
                        NSSize(width: 160, height: 900),
                        NSSize(width: 320, height: 900),
                        NSSize(width: 520, height: 900),
                    ] {
                        window.setContentSize(size)
                        try await Task.sleep(for: .milliseconds(35))
                        host.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        let scrolling = try XCTUnwrap(graphViewport(in: host),
                            "The Git Graph must keep its own native ScrollView for every size")
                        XCTAssertGreaterThan(scrolling.contentView.bounds.height, 0)
                        if let stableScroll {
                            XCTAssertTrue(scrolling === stableScroll,
                                          "Resizing must not replace the native scroll host")
                        } else {
                            stableScroll = scrolling
                        }
                        let documentWidth = try XCTUnwrap(scrolling.documentView?.frame.width)
                        let viewportWidth = scrolling.contentView.bounds.width
                        XCTAssertGreaterThan(viewportWidth, 75)
                        XCTAssertLessThanOrEqual(documentWidth, viewportWidth + 2,
                            "Graph must stay inside \(size), font \(fontSize), \(mode), dark=\(dark)")
                        XCTAssertGreaterThan(scrolling.documentView?.frame.height ?? 0,
                                             scrolling.contentView.bounds.height + 100,
                            "The full Graph must contribute to scroll height without going blank")
                        if size.width == 320 {
                            let elements = (host.accessibilityChildren() as? [NSObject] ?? [])
                                .flatMap(descendants)
                            if mode == .tree && dark {
                                heightByFont[fontSize] = scrolling.documentView?.frame.height
                            }
                            if mode == .tree && fontSize == 14 {
                                let bitmap = try XCTUnwrap(
                                    host.bitmapImageRepForCachingDisplay(in: host.bounds)
                                )
                                host.cacheDisplay(in: host.bounds, to: bitmap)
                                let picture = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                                let proof = XCTAttachment(data: picture, uniformTypeIdentifier: "public.png")
                                proof.name = dark ? "Dense Graph in dark appearance" : "Dense Graph in light appearance"
                                proof.lifetime = .keepAlways
                                add(proof)
                                let backdrop = try XCTUnwrap(bitmap.colorAt(
                                    x: bitmap.pixelsWide - 5, y: 5
                                )?.usingColorSpace(.sRGB))
                                if dark {
                                    darkBackground = backdrop
                                } else {
                                    let before = try XCTUnwrap(darkBackground)
                                    let luminance: (NSColor) -> CGFloat = { color in
                                        color.redComponent * 0.2126
                                            + color.greenComponent * 0.7152
                                            + color.blueComponent * 0.0722
                                    }
                                    XCTAssertGreaterThan(luminance(backdrop),
                                                         luminance(before) + 0.25,
                                        "Light appearance must actually repaint the Git panel")
                                }
                            }
                            if fontSize == 9 && mode == .tree && dark {
                                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                                host.cacheDisplay(in: host.bounds, to: bitmap)
                                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                                attachment.name = "Dense Graph with Unicode refs and 20 tracks"
                                attachment.lifetime = .keepAlways
                                add(attachment)
                            }
                            XCTAssertTrue(elements.contains {
                                attribute($0, "accessibilityRole") as? String == "AXButton"
                                    && attribute($0, "accessibilityLabel") as? String
                                        == "Dense main 3"
                            }, "Current HEAD must remain accessible with \(mode), font \(fontSize)")
                        }
                        combinations += 1
                    }
                }
            }
        }
        // At the most constrained width, verify the actual interactive commit
        // control, not merely the graph's document size or accessibility label.
        window.setContentSize(NSSize(width: 120, height: 280))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let narrowScroll = try XCTUnwrap(graphViewport(in: host))
        narrowScroll.contentView.scroll(to: .zero)
        narrowScroll.reflectScrolledClipView(narrowScroll.contentView)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func narrowCommitButton() throws -> NSObject {
            let nodes = (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(descendants)
            return try XCTUnwrap(nodes.first {
                attribute($0, "accessibilityRole") as? String == "AXButton"
                    && attribute($0, "accessibilityLabel") as? String == "Dense main 3"
            }, "A 120pt Graph must still expose the current HEAD's native button")
        }
        let head = try XCTUnwrap(model.graphCommits.first { $0.subject == "Dense main 3" })
        XCTAssertFalse(model.expandedCommitIDs.contains(head.id))
        let selector = NSSelectorFromString("accessibilityPerformPress")
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        func pressCommit(_ button: NSObject, expanded: Bool, message: String) async throws {
            XCTAssertEqual(model.expandedCommitIDs.contains(head.id), !expanded,
                           "The next press must start from the opposite state")
            XCTAssertTrue(button.responds(to: selector))
            let perform = unsafeBitCast(button.method(for: selector), to: Action.self)
            XCTAssertTrue(perform(button, selector), "The native button must accept AXPress")
            // AXPress acknowledges delivery, not synchronous SwiftUI state mutation.
            // Let the main run loop deliver the action, then verify its real effect.
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while model.expandedCommitIDs.contains(head.id) != expanded,
                  ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.expandedCommitIDs.contains(head.id), expanded, message)
        }
        for expanded in [true, false] {
            try await pressCommit(try narrowCommitButton(), expanded: expanded,
                                  message: "The 120pt native click must toggle the correct commit")
        }
        XCTAssertEqual(combinations, 48)
        let minimumHeight = try XCTUnwrap(heightByFont[9])
        let maximumHeight = try XCTUnwrap(heightByFont[18])
        XCTAssertGreaterThan(maximumHeight, minimumHeight + 100,
                             "Graph layout must actually react to minimum/maximum panel typography")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), current)
        XCTAssertEqual(try git(["-c", "core.quotePath=false", "status", "--porcelain=v1"]),
                       "A  " + filename,
                       "Layout, theme and mode must not mutate the real index or working tree")

        // Combine the two independent stressors: 1,026 changed files and a
        // dense 20-branch DAG. Changes must not bury or resize Graph's document.
        // A taller viewport lets both native surfaces expose complete rows
        // while retaining the 120pt narrow-width pressure.
        window.setContentSize(NSSize(width: 120, height: 560))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let changesScroll = try XCTUnwrap(changesViewport(in: host, above: narrowScroll))
        let previousChangesHeight = try XCTUnwrap(changesScroll.documentView?.frame.height)
        let previousGraphHeight = try XCTUnwrap(narrowScroll.documentView?.frame.height)
        for index in 0..<1025 {
            try "staged \(index)\n".write(
                to: repository.appendingPathComponent("mass-change-\(index).txt"),
                atomically: true, encoding: .utf8
            )
        }
        _ = try git(["add", "-A"])
        model.refresh()
        let bigChangesDeadline = Date().addingTimeInterval(25)
        var increasedHeight: CGFloat = 0
        while Date() < bigChangesDeadline {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            increasedHeight = changesScroll.documentView?.frame.height ?? 0
            if !model.isRefreshing && model.stagedEntries.count == 1026
                && increasedHeight > previousChangesHeight + 5_000 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(model.stagedEntries.count, 1026)
        XCTAssertGreaterThan(increasedHeight, previousChangesHeight + 5_000,
                             "1,026 staged rows must enlarge only the Changes document")
        let liveScroll = try XCTUnwrap(graphViewport(in: host))
        XCTAssertTrue(liveScroll === narrowScroll, "A large stage must not recreate Graph's scroll host")
        XCTAssertTrue(changesViewport(in: host, above: liveScroll) === changesScroll)
        XCTAssertEqual(liveScroll.documentView?.frame.height ?? 0, previousGraphHeight, accuracy: 2)
        XCTAssertEqual(CommitGraphLayout(commits: model.graphCommits).laneCount, graph.laneCount,
                       "Staging files must not change the real Git DAG or its lanes")

        let graphOffset = liveScroll.contentView.bounds.minY
        changesScroll.contentView.scroll(to: NSPoint(x: 0, y: 1000))
        changesScroll.reflectScrolledClipView(changesScroll.contentView)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertGreaterThan(changesScroll.contentView.bounds.minY, 500)
        XCTAssertEqual(liveScroll.contentView.bounds.minY, graphOffset, accuracy: 1)
        liveScroll.contentView.scroll(to: .zero)
        liveScroll.reflectScrolledClipView(liveScroll.contentView)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let visibleGraph = try narrowCommitButton()
        let frame = try XCTUnwrap((attribute(visibleGraph, "accessibilityFrame") as? NSValue)?.rectValue)
        XCTAssertTrue(liveScroll.contentView.convert(liveScroll.contentView.bounds, to: nil)
            .intersects(window.convertFromScreen(frame)),
            "Graph must remain visible while Changes is scrolled deeply")
        try await pressCommit(visibleGraph, expanded: true,
                              message: "The dense HEAD must remain independently actionable")
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let picture = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: picture, uniformTypeIdentifier: "public.png")
        attachment.name = "Dense Graph after staging 1026 files in 120pt panel"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), current)
    }

    func testChangesNavigationRevealsRealRowsAcrossSectionsAndModes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-ChangesViewport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: root.path)
            guard result.status == 0 else {
                throw NSError(domain: "ChangesViewport", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
        }
        try git(["init", "-q", "-b", "main"])
        for section in ["staged", "worktree"] {
            let folder = root.appendingPathComponent(section)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<1_000 {
                try Data("content".utf8).write(to: folder.appendingPathComponent(String(format: "%04d.swift", index)))
            }
        }
        try git(["add", "--", "staged"])
        try Data("modified".utf8).write(to: root.appendingPathComponent("staged/0000.swift"))
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.dock.select(.git)
        let model = GitStatusModel()
        defer { model.sync(root: "") }
        let config = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".toml")
        defer { try? FileManager.default.removeItem(at: config) }
        let settings = AppSettings(configURL: config)
        var opened = 0
        func panel(scale: CGFloat) -> some View {
            GitPanel(settings: settings, model: model, manager: manager, project: project,
                     sshHost: nil, openFile: { _ in opened += 1 }, openDiff: { _, _ in opened += 1 },
                     openCommitDiff: { _, _ in opened += 1 })
                .environment(\.panelFontScale, scale)
        }
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 320, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: panel(scale: 1))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)
        func views(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views)
        }
        func wait(_ message: String, condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while .now < deadline {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail(message)
            throw NSError(domain: "ChangesViewport", code: 1)
        }
        try await wait("The two actual change sections must load") {
            model.hasResolvedStatus && model.stagedEntries.count == 1_000 && model.changedEntries.count == 1_001
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)
        func attribute(_ node: NSObject, _ name: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(name)) else { return nil }
            return node.value(forKey: name)
        }
        func elements(_ node: NSObject) -> [NSObject] {
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return [node] + children.flatMap(elements)
        }
        for mode in [GitViewMode.tree, .list] {
            settings.gitViewMode = mode
            for scale: CGFloat in [0.8, 1.6] {
                host.rootView = panel(scale: scale)
                window.setContentSize(.init(width: scale > 1 ? 160 : 440, height: 500))
                try await wait("The native Changes host must mount") {
                    views(host).contains { $0 is TreeKeyboardView }
                        && views(host).contains { ($0 as? NSScrollView)?.contentSize.height ?? 0 > 80 }
                }
                let keyboard = try XCTUnwrap(views(host).compactMap { $0 as? TreeKeyboardView }.first)
                let scroll = try XCTUnwrap(views(host).compactMap { $0 as? NSScrollView }.first {
                    $0.contentSize.height > 80
                })
                XCTAssertTrue(window.makeFirstResponder(keyboard))
                let display = model.displayChanges(mode: mode, closed: [])
                XCTAssertEqual(display.navigation.count, 2_001 + (mode == .tree ? 3 : 0))
                let targetRows = [display.stagedRows.last,
                                  display.changedRows.first(where: { $0.row.path == "staged/0000.swift" }),
                                  display.changedRows.last,
                                  display.stagedRows.first(where: { $0.row.path == "staged/0000.swift" })]
                for target in targetRows {
                    let target = try XCTUnwrap(target)
                    let key = GitStatusModel.ChangeSelection(scope: model.currentScope,
                        repository: model.repoRoot, section: target.kind.rawValue, path: target.row.path)
                    model.changeCursor = key
                    let expected = target.row.accessibilityLabel + ", " + target.row.path
                    try await wait("Changes cursor must reveal the actual row: " + expected) {
                        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
                        return (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(elements).contains {
                            guard attribute($0, "accessibilityLabel") as? String == expected,
                                  let frame = (attribute($0, "accessibilityFrame") as? NSValue)?.rectValue else { return false }
                            return window.convertFromScreen(frame).intersects(viewport)
                        }
                    }
                    XCTAssertEqual(model.changeCursor, key)
                    XCTAssertTrue(model.selectedChanges.isEmpty)
                    XCTAssertEqual(opened, 0)
                }
                if mode == .tree {
                    let folderKeys = display.selections.filter(\.isDirectory)
                    let folderPaths = Set(folderKeys.map(\.path))
                    for (index, key) in folderKeys.enumerated() {
                        model.selectChange(key, visible: display.selections, toggling: index > 0)
                    }
                    func press(_ keyCode: UInt16) throws {
                        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                            context: nil, characters: "", charactersIgnoringModifiers: "",
                            isARepeat: false, keyCode: keyCode))
                        XCTAssertTrue(keyboard.onKeyDown(event))
                    }
                    try press(123)
                    try await wait("Closing Changes folders should hide every selected subtree") {
                        let rows = model.displayChanges(mode: .tree, closed: []).navigation
                        return rows.count == folderKeys.count && Set(rows.map(\.row.path)) == folderPaths
                            && rows.allSatisfy { !$0.row.isExpanded }
                    }
                    try press(124)
                    try await wait("Opening Changes folders should restore all staged and unstaged rows") {
                        model.displayChanges(mode: .tree, closed: []).selections.keys == display.selections.keys
                    }
                    XCTAssertEqual(model.selectedChanges, Set(folderKeys))
                    XCTAssertTrue(window.firstResponder === keyboard)
                    XCTAssertEqual(opened, 0)
                    model.clearChangeSelection()
                }
                XCTAssertTrue(views(host).contains { $0 === scroll })
            }
        }
    }

    func testGraphRemainsVisibleAfterResizeChangesAndHistoryRewrite() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitVisibility-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }

        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: repository.path)
            guard result.status == 0 else {
                throw NSError(domain: "GitPanelVisibility", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        try initializeGitFixture(in: repository, name: "Bailey Visibility Test", email: "visibility@example.invalid")
        try importGitFixtureHistory(in: repository, commits: (0..<80).map { index in
            GitFixtureCommit(message: "visible-history-\(index)",
                             file: ("file-\(index).txt", Data("original \(index)\n".utf8)))
        })

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        manager.addLocalFolders([repository])
        let project = try XCTUnwrap(manager.selectedProject)
        project.dock.select(.git)
        let model = GitStatusModel()
        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 338, height: 790),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        let host = NSHostingView(rootView: GitPanel(
            model: model, manager: manager, project: project, sshHost: nil,
            openFile: { _ in }, openDiff: { _, _ in }, openCommitDiff: { _, _ in }
        ).environment(\.colorScheme, .dark))
        // The actual Dock fixes the panel's width; a standalone host must do the same.
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)

        func visibleScroll() -> NSScrollView? {
            graphViewport(in: host)
        }

        func keyboardViews(in view: NSView) -> [TreeKeyboardView] {
            let own = (view as? TreeKeyboardView).map { [$0] } ?? []
            return own + view.subviews.flatMap(keyboardViews)
        }

        func capture() throws -> NSBitmapImageRep {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }

        func contrastingPixels(_ bitmap: NSBitmapImageRep, x: Range<Int>, y: Range<Int>) -> Int {
            // The test window is sized in points; bitmap pixels can be Retina-scaled.
            // A light theme must not pass just because its empty background is white.
            guard let background = bitmap.colorAt(
                x: bitmap.pixelsWide - 5, y: bitmap.pixelsHigh - 5
            )?.usingColorSpace(.deviceRGB) else { return 0 }
            let xScale = CGFloat(bitmap.pixelsWide) / max(1, host.bounds.width)
            let yScale = CGFloat(bitmap.pixelsHigh) / max(1, host.bounds.height)
            let columns = Int(CGFloat(x.lowerBound) * xScale)..<min(
                bitmap.pixelsWide, Int(CGFloat(x.upperBound) * xScale)
            )
            let rows = Int(CGFloat(y.lowerBound) * yScale)..<min(
                bitmap.pixelsHigh, Int(CGFloat(y.upperBound) * yScale)
            )
            var count = 0
            for row in rows {
                for column in columns {
                    guard let rgb = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.deviceRGB)
                    else { continue }
                    if max(abs(rgb.redComponent - background.redComponent),
                           abs(rgb.greenComponent - background.greenComponent),
                           abs(rgb.blueComponent - background.blueComponent)) > 0.2 {
                        count += 1
                    }
                }
            }
            return count
        }

        // Derive the pixel probes from the mounted native viewport, not the
        // height of unrelated controls above Git Changes and Graph.
        func viewportTop(_ viewport: NSScrollView) -> CGFloat {
            let clip = viewport.contentView
            let rect = host.convert(clip.bounds, from: clip)
            return host.isFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY
        }

        func viewportPixels(
            _ bitmap: NSBitmapImageRep, in viewport: NSScrollView,
            x: Range<Int>, height: CGFloat
        ) -> Int {
            let top = viewportTop(viewport)
            let bottom = top + min(height, viewport.contentView.bounds.height)
            let start = max(0, Int(top.rounded(.up)))
            let end = min(Int(host.bounds.height), Int(bottom.rounded(.down)))
            guard start < end else { return 0 }
            return contrastingPixels(bitmap, x: x, y: start..<end)
        }

        func graphRowPixels(_ bitmap: NSBitmapImageRep, in viewport: NSScrollView, rows: Int = 1) -> Int {
            viewportPixels(bitmap, in: viewport, x: 40..<310,
                           height: RecentCommitsView.commitRowHeight(1) * CGFloat(rows))
        }

        func waitFor(_ condition: () -> Bool) async throws -> Bool {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(40))
            }
            return false
        }

        let initialLoaded = try await waitFor {
            model.hasResolvedStatus && !model.isRefreshing && model.recentCommits.count >= 30
        }
        XCTAssertTrue(initialLoaded, "The initial 80-commit repository must load actual Git history")
        XCTAssertEqual(model.totalChangeCount, 0)
        let scroll = try XCTUnwrap(visibleScroll())
        let graphRendered = try await waitFor {
            (scroll.documentView?.frame.height ?? 0) >= CGFloat(model.recentCommits.count) * 36
        }
        XCTAssertTrue(graphRendered, "The initial native graph must be rendered before the resize sequence")
        let initialHeight = scroll.documentView?.frame.height ?? 0
        XCTAssertGreaterThan(initialHeight, scroll.contentView.bounds.height)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, initialHeight - 100)))
        scroll.reflectScrolledClipView(scroll.contentView)
        for size in [
            NSSize(width: 160, height: 125),
            NSSize(width: 250, height: 320),
            NSSize(width: 338, height: 790),
            NSSize(width: 160, height: 180),
            NSSize(width: 338, height: 790),
        ] {
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertGreaterThan(scroll.documentView?.frame.height ?? 0, 658)

        let staged = repository.appendingPathComponent("stage-visible.txt")
        try "staged\n".write(to: staged, atomically: true, encoding: .utf8)
        _ = try git(["add", staged.lastPathComponent])
        model.refresh()
        let stagedLoaded = try await waitFor { model.stagedEntries.count == 1 && !model.isRefreshing }
        XCTAssertTrue(stagedLoaded)

        for index in 0..<1_024 {
            try "changed \(index)\n".write(
                to: repository.appendingPathComponent("file-\(index).txt"),
                atomically: true, encoding: .utf8
            )
        }
        _ = try git(["add", "-A"])
        model.refresh()
        // Native rows can publish after the status model settles.
        let changesScroll = try XCTUnwrap(changesViewport(in: host, above: scroll))
        let manyLoaded = try await waitFor {
            model.stagedEntries.count == 1_025 && !model.isRefreshing
                && (changesScroll.documentView?.frame.height ?? 0) > 500
        }
        XCTAssertTrue(manyLoaded, "Staging 1,025 changes must expand the Changes document")
        let expandedHeight = changesScroll.documentView?.frame.height ?? 0
        let previousGraphOffset = scroll.contentView.bounds.minY
        changesScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, expandedHeight - 300)))
        changesScroll.reflectScrolledClipView(changesScroll.contentView)
        XCTAssertEqual(scroll.contentView.bounds.minY, previousGraphOffset, accuracy: 1)

        try FileManager.default.removeItem(at: staged)
        _ = try git(["reset", "--hard", "HEAD"])
        model.refresh()
        let cleared = try await waitFor {
            model.totalChangeCount == 0 && !model.isRefreshing
                && (changesScroll.documentView?.frame.height ?? .infinity) < expandedHeight - 500
        }
        XCTAssertTrue(cleared, "Clearing 1,025 changes must shrink the Changes document without changing HEAD")
        XCTAssertTrue(visibleScroll() === scroll, "Ordinary Git status refresh must retain Graph scroll identity")
        XCTAssertTrue(changesViewport(in: host, above: scroll) === changesScroll)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let sameHead = try capture()
        XCTAssertGreaterThan(graphRowPixels(sameHead, in: scroll), 80,
                             "Existing Git Graph rows must remain visible after clearing changes")

        let originalKeyboardHosts = keyboardViews(in: host)
        XCTAssertEqual(originalKeyboardHosts.count, 2)
        let nativeResponder = try XCTUnwrap(originalKeyboardHosts.first { $0.enclosingScrollView === scroll })
        XCTAssertTrue(window.makeFirstResponder(nativeResponder))

        let rootCommit = try git(["rev-parse", "HEAD~79"])
        _ = try git(["reset", "--hard", rootCommit])
        model.refresh()
        let rewritten = try await waitFor {
            guard model.recentCommits.count == 1, !model.isRefreshing,
                  let live = visibleScroll()
            else { return false }
            return (live.documentView?.frame.height ?? .infinity) < 1_100
        }
        XCTAssertTrue(rewritten, "Rewriting history must update the offscreen Graph height")
        XCTAssertTrue(visibleScroll() === scroll,
                      "Changing HEAD should update the Graph without replacing the native scroll host")

        let liveScroll = try XCTUnwrap(visibleScroll())
        let finalHeight = liveScroll.documentView?.frame.height ?? 0
        XCTAssertGreaterThanOrEqual(finalHeight, 36, "The standalone Graph must contain the remaining commit row")
        XCTAssertLessThan(finalHeight, 1_100)
        XCTAssertEqual(model.graphCommits.count, 1)
        let maxOffset = max(0, finalHeight - liveScroll.contentView.bounds.height)
        XCTAssertLessThanOrEqual(liveScroll.contentView.bounds.minY, maxOffset + 1)

        liveScroll.contentView.scroll(to: .zero)
        liveScroll.reflectScrolledClipView(liveScroll.contentView)
        let reduced = try capture()
        XCTAssertGreaterThan(graphRowPixels(reduced, in: liveScroll), 80,
                             "The actual commit row, not just the model or Graph header, must paint")
        XCTAssertGreaterThan(viewportPixels(reduced, in: changesScroll, x: 80..<280,
                                           height: changesScroll.documentView?.frame.height ?? 0), 80,
                             "The clean working-tree state must be painted")
        let headerBottom = Int(viewportTop(liveScroll).rounded(.down))
        let headerTop = max(0, headerBottom - Int(PanelSectionHeader.viewportHeight(1)))
        XCTAssertGreaterThan(contrastingPixels(reduced, x: 10..<180, y: headerTop..<headerBottom), 80,
                             "The GIT GRAPH section header must be painted")
        let keyboards = keyboardViews(in: host)
        XCTAssertEqual(keyboards.count, 2, "Git Changes and Graph must keep one native keyboard host each")
        XCTAssertTrue(keyboards.allSatisfy { $0.window === window })
        XCTAssertEqual(Set(keyboards.map(ObjectIdentifier.init)),
                       Set(originalKeyboardHosts.map(ObjectIdentifier.init)),
                       "HEAD changes must not recreate the native keyboard hosts")
        XCTAssertTrue(window.firstResponder === nativeResponder,
                      "HEAD changes must preserve the active native keyboard responder")

        let image = try XCTUnwrap(reduced.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: image, uniformTypeIdentifier: "public.png")
        attachment.name = "Git Graph after offscreen history rewrite"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Updating another ref can rewrite the visible DAG without moving HEAD.
        // The normal scroll host must update its content height without remounting.
        let unchangedHead = try git(["rev-parse", "HEAD"])
        try importGitFixtureHistory(in: repository, commits: (0..<75).map {
            GitFixtureCommit(message: "topic-history-\($0)")
        }, parent: unchangedHead, reference: "refs/heads/topic")
        model.refresh()
        let topicLoaded = try await waitFor {
            !model.isRefreshing && model.recentCommits.count > 1
        }
        XCTAssertTrue(topicLoaded)
        for _ in 0..<4 where model.hasMoreRecentCommits {
            XCTAssertTrue(model.loadMoreCommits())
            let completePage = try await waitFor { !model.isRefreshing && !model.isLoadingMoreCommits }
            XCTAssertTrue(completePage)
        }
        let topicScroll = try XCTUnwrap(visibleScroll())
        let topicRendered = try await waitFor {
            (topicScroll.documentView?.frame.height ?? 0) > finalHeight + 800
        }
        XCTAssertTrue(topicRendered, "The expanded branch history must occupy native scroll space")
        let largeHistoryHeight = topicScroll.documentView?.frame.height ?? 0
        topicScroll.contentView.scroll(to: NSPoint(
            x: 0, y: max(0, largeHistoryHeight - topicScroll.contentView.bounds.height)
        ))
        topicScroll.reflectScrolledClipView(topicScroll.contentView)

        _ = try git(["update-ref", "-d", "refs/heads/topic"])
        model.refresh()
        let topicRemoved = try await waitFor {
            model.recentCommits.count == 1 && !model.isRefreshing
                && (topicScroll.documentView?.frame.height ?? .infinity) <= finalHeight + 1
        }
        XCTAssertTrue(topicRemoved, "Removing the branch must restore the single-commit native height")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), unchangedHead)
        XCTAssertTrue(visibleScroll() === topicScroll,
                      "A branch ref update must not unnecessarily reset keyboard and scroll identity")
        let reducedHistoryHeight = topicScroll.documentView?.frame.height ?? 0
        topicScroll.contentView.scroll(to: .zero)
        topicScroll.reflectScrolledClipView(topicScroll.contentView)
        let afterRefRemoval = try capture()
        XCTAssertGreaterThan(graphRowPixels(afterRefRemoval, in: topicScroll), 80,
                             "The current HEAD commit must still be painted after ref-only history rewrite")

        // Stash is another synthetic Graph node: changing it does not move HEAD.
        let trackedFile = repository.appendingPathComponent("file-0.txt")
        try "stash only\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        _ = try git(["stash", "push", "-m", "graph-visibility-stash"])
        model.refresh()
        let stashLoaded = try await waitFor {
            !model.isRefreshing && model.graphCommits.contains { $0.stash != nil }
                && (scroll.documentView?.frame.height ?? 0) > reducedHistoryHeight + 15
        }
        XCTAssertTrue(stashLoaded, "Creating the stash must add a row to the native Graph")
        XCTAssertTrue(visibleScroll() === scroll)
        let stashHeight = scroll.documentView?.frame.height ?? 0

        _ = try git(["stash", "drop", "stash@{0}"])
        model.refresh()
        let stashRemoved = try await waitFor {
            !model.isRefreshing && model.graphCommits.count == 1
                && !model.graphCommits.contains(where: { $0.stash != nil })
                && (scroll.documentView?.frame.height ?? .infinity) < stashHeight
        }
        XCTAssertTrue(stashRemoved, "Dropping the stash must remove its row from the native Graph")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), unchangedHead)
        XCTAssertTrue(visibleScroll() === scroll)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let afterStashRemoval = try capture()
        XCTAssertGreaterThan(graphRowPixels(afterStashRemoval, in: scroll), 80,
                             "The current HEAD commit must remain painted after Stash removal")

        // Reproduce Bailey's own commit completion, not only external Git changes.
        let previousHEAD = try git(["rev-parse", "HEAD"])
        let previousCommit = try XCTUnwrap(model.graphCommits.first)
        model.expandedCommitIDs.insert(previousCommit.id)
        let newFile = repository.appendingPathComponent("native-graph-commit.txt")
        try "native commit\n".write(to: newFile, atomically: true, encoding: .utf8)
        _ = try git(["add", "--", newFile.lastPathComponent])
        model.refresh()
        let stagedForNativeCommit = try await waitFor {
            !model.isRefreshing && model.stagedEntries.count == 1
        }
        XCTAssertTrue(stagedForNativeCommit)
        model.commit(message: "Native Git Graph regression")
        let completed = try await waitFor {
            !model.isBusy && !model.isRefreshing
                && model.graphCommits.count == 2
                && model.graphCommits.first?.subject == "Native Git Graph regression"
        }
        XCTAssertTrue(completed, "A native commit must finish with the new Graph visible")
        XCTAssertNotEqual(try git(["rev-parse", "HEAD"]), previousHEAD)
        XCTAssertEqual(try git(["log", "-1", "--format=%s"]), "Native Git Graph regression")
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
        let updatedGraph = model.graphCommits
        XCTAssertEqual(updatedGraph[1].hash, previousHEAD)
        XCTAssertTrue(model.expandedCommitIDs.contains(previousCommit.id),
                      "The older commit must remain expanded after a new HEAD is appended")
        let layout = CommitGraphLayout(commits: updatedGraph)
        XCTAssertEqual(layout.rows[0].node.lane, layout.rows[1].node.lane)
        XCTAssertTrue(layout.rows[0].links.contains {
            if case .outgoing(let rail) = $0 {
                return rail.lane == layout.rows[1].node.lane
            }
            return false
        }, "The new HEAD must draw an outgoing rail toward its parent")
        XCTAssertTrue(layout.rows[1].links.contains {
            if case .incoming(let rail) = $0 {
                return rail.lane == layout.rows[0].node.lane
            }
            return false
        }, "The parent must receive the same Git rail")
        XCTAssertTrue(visibleScroll() === scroll)
        XCTAssertEqual(Set(keyboardViews(in: host).map(ObjectIdentifier.init)),
                       Set(originalKeyboardHosts.map(ObjectIdentifier.init)),
                       "A native commit must preserve keyboard host identity")
        XCTAssertTrue(window.firstResponder === nativeResponder)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let axStatus = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(
                AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                kAXWindowsAttribute as CFString, &windows
            ).rawValue
        }.value
        XCTAssertEqual(axStatus, AXError.success.rawValue)
        func attribute(_ object: NSObject, _ key: String) -> Any? {
            guard object.responds(to: NSSelectorFromString(key)) else { return nil }
            return object.value(forKey: key)
        }
        func descendants(_ object: NSObject) -> [NSObject] {
            let children = attribute(object, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(object, "accessibilityChildren") as? [NSObject] ?? []
            return [object] + children.flatMap(descendants)
        }
        func commitButton(_ subject: String) -> NSObject? {
            let accessible = (host.accessibilityChildren() as? [NSObject] ?? [])
                .flatMap(descendants)
            return accessible.first {
                attribute($0, "accessibilityRole") as? String == "AXButton"
                    && attribute($0, "accessibilityLabel") as? String == subject
            }
        }
        let newHeadRendered = try await waitFor { commitButton(updatedGraph[0].subject) != nil }
        XCTAssertTrue(newHeadRendered, "The new HEAD button must be rendered before testing keyboard actions")
        let committedImage = try capture()
        XCTAssertGreaterThan(graphRowPixels(committedImage, in: scroll, rows: 2), 80,
                             "Both commit rows must repaint after Bailey commits")
        let committedPNG = try XCTUnwrap(committedImage.representation(using: .png, properties: [:]))
        let committedAttachment = XCTAttachment(data: committedPNG,
                                                uniformTypeIdentifier: "public.png")
        committedAttachment.name = "Native Git commit updates connected Graph without changing Project"
        committedAttachment.lifetime = .keepAlways
        add(committedAttachment)
        // Exercise the native keyboard row action without stealing the user's desktop.
        func sendGraphKey(_ keyCode: UInt16, characters: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode
            ))
            nativeResponder.keyDown(with: event)
        }
        try sendGraphKey(126, characters: "\u{F700}") // Up: previous HEAD to new HEAD
        try sendGraphKey(49, characters: " ") // Space: same disclosure action as a row click
        let keyboardExpanded = try await waitFor {
            model.expandedCommitIDs.contains(updatedGraph[0].id)
        }
        XCTAssertTrue(keyboardExpanded,
                      "The new HEAD must still accept the native Graph row action")
        try sendGraphKey(49, characters: " ")
        let keyboardCollapsed = try await waitFor {
            !model.expandedCommitIDs.contains(updatedGraph[0].id)
        }
        XCTAssertTrue(keyboardCollapsed)
        XCTAssertTrue(model.expandedCommitIDs.contains(previousCommit.id),
                      "Toggling a new commit must not collapse another existing commit")

        // The same rendered controls must respond to native AXPress.
        func pressCommit(_ subject: String) async throws {
            let rendered = try await waitFor { commitButton(subject) != nil }
            XCTAssertTrue(rendered, "A real, pressable Graph commit button must exist for \(subject)")
            let row = try XCTUnwrap(commitButton(subject))
            let selector = NSSelectorFromString("accessibilityPerformPress")
            XCTAssertTrue(row.responds(to: selector))
            typealias Action = @convention(c) (AnyObject, Selector) -> Bool
            let perform = unsafeBitCast(row.method(for: selector), to: Action.self)
            XCTAssertTrue(perform(row, selector),
                          "Graph commit must perform the native accessibility click")
        }
        try await pressCommit("Native Git Graph regression")
        let axExpanded = try await waitFor { model.expandedCommitIDs.contains(updatedGraph[0].id) }
        XCTAssertTrue(axExpanded)
        try await pressCommit("Native Git Graph regression")
        let axCollapsed = try await waitFor { !model.expandedCommitIDs.contains(updatedGraph[0].id) }
        XCTAssertTrue(axCollapsed)
        try await pressCommit("visible-history-0")
        let parentCollapsed = try await waitFor { !model.expandedCommitIDs.contains(previousCommit.id) }
        XCTAssertTrue(parentCollapsed)
        try await pressCommit("visible-history-0")
        let parentExpanded = try await waitFor { model.expandedCommitIDs.contains(previousCommit.id) }
        XCTAssertTrue(parentExpanded)

        // A single successful refresh is insufficient: each new HEAD must update
        // the native, still-mounted graph without destroying prior rows or rails.
        var previousOID = updatedGraph[0].hash
        for index in 1...5 {
            let filename = "native-followup-\(index).txt"
            try "followup \(index)\n".write(
                to: repository.appendingPathComponent(filename), atomically: true, encoding: .utf8
            )
            _ = try git(["add", "--", filename])
            model.refresh()
            let stagedReady = try await waitFor {
                !model.isRefreshing && model.stagedEntries.count == 1
            }
            XCTAssertTrue(stagedReady)
            let subject = "Native followup \(index)"
            model.commit(message: subject)
            let committed = try await waitFor {
                !model.isBusy && !model.isRefreshing && model.graphCommits.first?.subject == subject
            }
            XCTAssertTrue(committed, "The \(index)th native commit must update the mounted Graph")
            let records = model.graphCommits
            let head = try XCTUnwrap(records.first)
            let parent = try XCTUnwrap(records.dropFirst().first)
            XCTAssertEqual(head.hash, try git(["rev-parse", "HEAD"]))
            XCTAssertEqual(parent.hash, previousOID, "The \(index)th HEAD must retain its true parent")
            let dag = CommitGraphLayout(commits: records)
            XCTAssertEqual(dag.rows[0].node.lane, dag.rows[1].node.lane)
            XCTAssertTrue(dag.rows[0].links.contains {
                if case .outgoing(let rail) = $0 {
                    return rail.lane == dag.rows[1].node.lane
                }
                return false
            }, "The \(index)th HEAD must paint its outgoing rail")
            XCTAssertTrue(dag.rows[1].links.contains {
                if case .incoming(let rail) = $0 {
                    return rail.lane == dag.rows[0].node.lane
                }
                return false
            }, "The \(index)th parent must paint its incoming rail")
            XCTAssertTrue(visibleScroll() === scroll, "Repeated commits must retain the scroll host")
            XCTAssertEqual(Set(keyboardViews(in: host).map(ObjectIdentifier.init)),
                           Set(originalKeyboardHosts.map(ObjectIdentifier.init)))
            try await pressCommit(subject)
            let expanded = try await waitFor { model.expandedCommitIDs.contains(head.id) }
            XCTAssertTrue(expanded, "The \(index)th HEAD must expand via real AXPress")
            try await pressCommit(subject)
            let collapsed = try await waitFor { !model.expandedCommitIDs.contains(head.id) }
            XCTAssertTrue(collapsed, "The \(index)th HEAD must collapse via real AXPress")
            previousOID = head.hash
        }
        XCTAssertEqual(try git(["rev-list", "--count", "HEAD"]), "7")

        // Amend rewrites an existing node rather than prepending another one:
        // the obsolete HEAD must disappear without breaking its live replacement.
        model.commit(message: "Native amended graph", amend: true)
        let amended = try await waitFor {
            !model.isBusy && !model.isRefreshing
                && model.graphCommits.first?.subject == "Native amended graph"
        }
        XCTAssertTrue(amended)
        let amendedHead = try XCTUnwrap(model.graphCommits.first)
        XCTAssertNotEqual(amendedHead.hash, previousOID)
        XCTAssertEqual(amendedHead.hash, try git(["rev-parse", "HEAD"]))
        XCTAssertFalse(model.graphCommits.contains { $0.hash == previousOID })
        XCTAssertEqual(try git(["rev-list", "--count", "HEAD"]), "7")
        try await pressCommit("Native amended graph")
        let amendedExpanded = try await waitFor {
            model.expandedCommitIDs.contains(amendedHead.id)
        }
        XCTAssertTrue(amendedExpanded, "Amended HEAD must remain clickable without changing Project")
        try await pressCommit("Native amended graph")
        let amendedCollapsed = try await waitFor {
            !model.expandedCommitIDs.contains(amendedHead.id)
        }
        XCTAssertTrue(amendedCollapsed)

        // AXPress bypasses pointer hit-testing. Send a real AppKit mouseDown/up
        // through the isolated offscreen NSWindow to catch stale hit regions.
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        func clickCommitInOffscreenWindow(_ subject: String) throws {
            let element = try XCTUnwrap(commitButton(subject))
            let rect = try XCTUnwrap(
                (attribute(element, "accessibilityFrame") as? NSValue)?.rectValue,
                "A native Graph button must provide its onscreen hit rectangle"
            )
            let point = window.convertPoint(fromScreen: NSPoint(x: rect.midX, y: rect.midY))
            XCTAssertTrue(window.contentView?.bounds.contains(point) == true,
                          "The Graph button must be located within its NSWindow")
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: kind, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0
                ))
                window.sendEvent(event)
            }
        }
        try clickCommitInOffscreenWindow("Native amended graph")
        let clickedExpanded = try await waitFor {
            model.expandedCommitIDs.contains(amendedHead.id)
        }
        XCTAssertTrue(clickedExpanded,
                      "Actual mouse down/up must expand new HEAD after repeated commits")
        try clickCommitInOffscreenWindow("Native amended graph")
        let clickedCollapsed = try await waitFor {
            !model.expandedCommitIDs.contains(amendedHead.id)
        }
        XCTAssertTrue(clickedCollapsed,
                      "Actual mouse down/up must collapse new HEAD without changing Project")
    }
}

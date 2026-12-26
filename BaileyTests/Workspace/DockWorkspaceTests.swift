import AppKit
import CoreGraphics
import Observation
import os
import XCTest
@testable import Bailey

@MainActor
final class DockWorkspaceTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testBuiltInPluginTabCanShareAProjectStackWithBrowserDiffAndPreview() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let markdown = directory.appendingPathComponent("guide.md")
        try "# Existing document\n".write(to: markdown, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        let other = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project, other]
        manager.selectProject(id: project.id)
        project.openFile(markdown.path)
        let fileTab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = fileTab.content else { return XCTFail("Expected Markdown owner") }
        try await file.waitForText()
        project.setFilePreviewMode(.sideBySide, for: fileTab)
        let companion = DockItem.filePreview(fileTab.id)
        XCTAssertNotNil(project.dock.group(containing: companion))

        let browser = BrowserTab(initialURL: "about:blank", initialFocus: .none, deferNativeCreation: true)
        let browserTab = PaneTab(content: .browser(browser))
        let diff = DiffTab(repoRoot: directory.path, path: "guide.md", source: .worktree,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, deferInitialRead: true)
        let diffTab = PaneTab(content: .diff(diff))
        project.append(browserTab)
        project.append(diffTab)
        let pluginTab = try XCTUnwrap(manager.openPluginCenter())
        let pluginItem = DockItem.tab(pluginTab.id)

        let dock = project.dock
        let browserItem = DockItem.tab(browserTab.id)
        let diffItem = DockItem.tab(diffTab.id)
        guard dock.compose(diffItem, with: browserItem) else { return XCTFail("Two ordinary tab owners can stack") }
        let stack = try XCTUnwrap(dock.composition(containing: browserItem))
        XCTAssertTrue(dock.compose(companion, with: stack.item))
        XCTAssertTrue(dock.compose(pluginItem, with: stack.item))
        XCTAssertEqual(dock.composition(containing: browserItem)?.members,
                       [browserItem, diffItem, companion, pluginItem])
        XCTAssertEqual(dock.workEntries.first(where: { $0.id == stack.item })?.tabIDs,
                       [browserTab.id, diffTab.id, pluginTab.id], "The built-in panel is an ordinary tab owner")
        XCTAssertFalse(dock.canCompose(.tab(UUID()), with: stack.item))
        XCTAssertFalse(dock.canCompose(stack.item, with: .tab(fileTab.id)), "Compositions remain flat")
        XCTAssertNil(browser.preparedWebView, "The move alone does not start WebKit")
        XCTAssertNil(diff.nativeSurface, "The move alone does not create a native Diff")

        manager.selectProject(id: other.id)
        XCTAssertNil(other.builtinTab(.plugins), "A project's built-in tab is not borrowed from another project")
        XCTAssertNil(other.dock.group(containing: browserItem))

        manager.selectProject(id: project.id)
        XCTAssertTrue(dock.detach(companion, from: stack.id))
        XCTAssertTrue(project.tabs.contains { $0 === fileTab })
        XCTAssertNotNil(dock.group(containing: companion))
        XCTAssertTrue(dock.compose(companion, with: stack.item))
        let saved = dock.snapshot(tabIDs: project.tabs.map(\.id))
        project.restoreDock(saved)
        XCTAssertNil(dock.group(containing: companion), "Preview companions remain session-only")
        XCTAssertEqual(dock.composition(containing: browserItem)?.members, [browserItem, diffItem, pluginItem])
        XCTAssertTrue(dock.detach(pluginItem, from: stack.id))
        XCTAssertEqual(dock.group(containing: pluginItem)?.selected, pluginItem)
    }

    func testMixedCompositionHasOneWorkStopAndNeverLeaksMembersToAnotherProject() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ["analysis.swift", "notes.txt"].map { directory.appendingPathComponent($0) }
        for path in paths { try "before\n".write(to: path, atomically: true, encoding: .utf8) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        let other = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project, other]
        manager.selectProject(id: project.id)
        project.openFile(paths[0].path)
        let first = try XCTUnwrap(project.selectedTab)
        project.openFile(paths[1].path)
        let second = try XCTUnwrap(project.selectedTab)
        guard case .file(let firstFile) = first.content, case .file(let secondFile) = second.content
        else { return XCTFail("Expected source editors") }
        try await firstFile.waitForText()
        try await secondFile.waitForText()

        let layout = manager.dockLayout.root
        let firstItem = DockItem.tab(first.id)
        let secondItem = DockItem.tab(second.id)
        let dock = project.dock
        guard dock.compose(.files, with: firstItem) else {
            return XCTFail("A Files tool and a regular text editor can share one outer tab")
        }
        let initial = try XCTUnwrap(dock.composition(containing: firstItem))
        guard dock.compose(secondItem, with: initial.item) else {
            return XCTFail("A third supported member can join without nesting")
        }
        let composition = try XCTUnwrap(dock.composition(containing: .files))
        XCTAssertEqual(composition.id, initial.id)
        XCTAssertEqual(composition.members, [firstItem, .files, secondItem])
        XCTAssertEqual(manager.dockLayout.root, layout, "Borrowing a tool must not move its window slot")
        XCTAssertEqual(project.tabs.map(\.id), [first.id, second.id])

        project.selectTab(second.id)
        XCTAssertEqual(dock.activeGroup?.selected, composition.item)
        XCTAssertTrue(project.focusedTab === second)
        project.selectAdjacentTab(backward: false)
        XCTAssertEqual(dock.activeGroup?.selected, composition.item)
        XCTAssertTrue(project.focusedTab === second, "A second member is not a second keyboard stop")

        manager.selectProject(id: other.id)
        XCTAssertNil(other.dock.composition(containing: .files))
        XCTAssertNil(other.dock.group(containing: firstItem))
        XCTAssertEqual(other.dock.group(containing: .files)?.id, layout.group(containing: .files)?.id)
        manager.selectProject(id: project.id)
        XCTAssertEqual(project.dock.composition(containing: .files)?.id, composition.id)
        XCTAssertTrue(project.tabs.contains { $0 === second })
    }

    func testBrowsingFromEmbeddedFilesDoesNotReplaceTheGroupAndExplicitOpenReusesThePreview() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = ["original.txt", "hover.txt", "replace.txt"].map { directory.appendingPathComponent($0) }
        for url in urls { try url.lastPathComponent.write(to: url, atomically: true, encoding: .utf8) }
        let project = Project(customDirectory: directory.path, layout: DockWindowLayout())
        project.openFile(urls[0].path)
        let original = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = original.content else { return XCTFail("Expected editable file") }
        try await file.waitForText()
        let dock = project.dock
        XCTAssertTrue(dock.compose(.files, with: .tab(original.id)))
        let composition = try XCTUnwrap(dock.composition(containing: .files))
        dock.select(.files)
        project.browseFile(urls[1].path)
        let group = try XCTUnwrap(dock.group(containing: composition.item))
        let transient = try XCTUnwrap(group.browsingTabID)
        XCTAssertEqual(group.selected, composition.item)
        XCTAssertEqual(dock.activeMember, .files)
        project.browseFile(urls[2].path)
        let replacement = try XCTUnwrap(dock.group(containing: composition.item)?.browsingTabID)
        XCTAssertNotEqual(replacement, transient)
        XCTAssertFalse(project.tabs.contains { $0.id == transient })
        XCTAssertEqual(dock.activeMember, .files)
        project.openFile(urls[2].path)
        XCTAssertEqual(project.focusedTab?.id, replacement)
        XCTAssertNil(dock.group(containing: .tab(replacement))?.browsingTabID)
        XCTAssertEqual(project.tabs.count, 2)
        project.openFile(urls[0].path)
        XCTAssertTrue(project.focusedTab === original)
        XCTAssertEqual(dock.activeGroup?.selected, composition.item)
    }

    func testDragOntoWorkCompositionUsesOneStackMarkerAndKeepsItsIdentity() throws {
        let project = Project(customDirectory: "/tmp", layout: DockWindowLayout())
        defer { project.terminateAll() }
        let dock = project.dock
        let first = PaneTab(content: .session(TerminalSession(launchCommand: "exec /bin/sh -i")))
        project.append(first)
        XCTAssertTrue(dock.compose(.files, with: .tab(first.id)))
        let original = try XCTUnwrap(dock.composition(containing: .files))
        let spare = try XCTUnwrap(dock.group(containing: .git))
        let source = PaneTab(content: .session(TerminalSession(launchCommand: "exec /bin/sh -i")))
        XCTAssertTrue(dock.place(.tab(source.id), in: spare.id))
        project.append(source)
        let browser = PaneTab(content: .browser(BrowserTab(initialFocus: .none, deferNativeCreation: true)))
        project.append(browser)
        XCTAssertTrue(dock.canCompose(.tab(browser.id), with: original.item))
        let drag = DockTabDragCoordinator()
        let bounds = CGRect(x: 30, y: 40, width: 1350, height: 850)
        drag.setRootFrame(bounds)
        drag.begin(.tab(source.id), dock: dock)
        let pane = try XCTUnwrap(DockLayout(dock.root, in: bounds, hiddenGroupIDs: dock.hiddenGroupIDs)
            .panes.first { $0.group.selected == original.item })
        let body = pane.frame.divided(atDistance: DockMetrics.standard.headerHeight, from: .minYEdge).remainder
        let center = CGPoint(x: body.midX, y: body.midY)
        drag.update(.tab(source.id), at: center, dock: dock)
        let position = try XCTUnwrap(drag.position)
        XCTAssertEqual(position.embedding, position.embeddingTarget)
        XCTAssertEqual(position.embedding?.target, original.item)
        XCTAssertTrue(drag.finish(project: project, at: center))
        let result = try XCTUnwrap(dock.composition(containing: .tab(source.id)))
        XCTAssertEqual(result.id, original.id)
        XCTAssertEqual(result.members, [.tab(first.id), .files, .tab(source.id)])
    }

    func testProjectPromotionDoesNotReuseTheWindowToolsCompositionIdentity() throws {
        let layout = DockWindowLayout()
        let viewing = DockWorkspaceModel(layout: layout)
        let editing = DockWorkspaceModel(layout: layout)
        XCTAssertTrue(viewing.compose(.git, with: .files))
        let shared = try XCTUnwrap(viewing.composition(containing: .files))
        XCTAssertTrue(viewing.setMemberTitleHidden(true, for: .files, in: shared.id))
        let persisted = try XCTUnwrap(viewing.composition(containing: .files))
        let a = DockItem.tab(UUID())
        let b = DockItem.tab(UUID())
        editing.syncTabs([try XCTUnwrap(a.tabID), try XCTUnwrap(b.tabID)], near: nil)
        XCTAssertTrue(editing.compose(a, with: persisted.item))
        let local = try XCTUnwrap(editing.composition(containing: a))
        XCTAssertNotEqual(local.id, persisted.id)
        XCTAssertTrue(local.isTitleHidden(.files))
        XCTAssertTrue(editing.setMemberTitleHidden(false, for: .files, in: local.id))
        XCTAssertTrue(viewing.composition(containing: .files)?.isTitleHidden(.files) == true)
        XCTAssertTrue(editing.setMemberTitleHidden(true, for: .git, in: local.id))
        XCTAssertTrue(editing.compose(b, with: local.item))
        XCTAssertTrue(editing.detach(.git, from: local.id))
        XCTAssertTrue(editing.detach(.files, from: local.id))
        XCTAssertEqual(editing.composition(containing: a)?.members, [a, b])
        XCTAssertNil(editing.composition(containing: a)?.hiddenTitles)
        XCTAssertEqual(editing.composition(containing: .files), persisted)
        XCTAssertEqual(viewing.composition(containing: .git), persisted)
    }

    func testCompositionMovesTwoToolsToOneOuterSlotWithoutMovingOtherTabs() throws {
        let window = workspaceApplication.makeWindow()
        defer { window.windowClosed() }
        let project = Project(customDirectory: "/fixture/compose", layout: window.dockLayout)
        window.projects = [project]
        window.selectProject(id: project.id)
        let dock = project.dock
        let filesGroup = try XCTUnwrap(dock.group(containing: .files))
        let gitGroup = try XCTUnwrap(dock.group(containing: .git))
        let workGroup = try XCTUnwrap(dock.root.groups.first { $0.isVacant })
        project.newSession(inGroup: gitGroup.id)
        let retained = try XCTUnwrap(project.selectedTab)

        XCTAssertTrue(dock.compose(.git, with: .files))
        let composition = try XCTUnwrap(dock.composition(containing: .git))
        let outer = DockItem.composition(composition.id)
        XCTAssertEqual(Set(composition.members), [.files, .git])
        XCTAssertEqual(dock.group(containing: .files)?.id, filesGroup.id)
        XCTAssertEqual(dock.group(containing: .git)?.id, filesGroup.id)
        XCTAssertEqual(dock.group(containing: outer)?.items, [outer])
        XCTAssertEqual(dock.group(containing: .tab(retained.id))?.id, gitGroup.id)
        XCTAssertTrue(project.tabs.contains { $0 === retained })
        XCTAssertNotNil(dock.root.group(id: workGroup.id))
        XCTAssertEqual(dock.workEntries.compactMap { $0.id.tabID }, [retained.id], "Pure tools are not work-tab candidates")
        XCTAssertFalse(window.dockLayout.availableTools.contains(.files))
        XCTAssertFalse(window.dockLayout.availableTools.contains(.git))
        XCTAssertFalse(dock.canCompose(.git, with: .files))

        XCTAssertTrue(dock.detach(.git, from: composition.id))
        XCTAssertNil(dock.composition(containing: .files))
        XCTAssertNil(dock.group(containing: outer))
        XCTAssertNotEqual(dock.group(containing: .files)?.id, dock.group(containing: .git)?.id)
        XCTAssertTrue(project.tabs.contains { $0 === retained })
        XCTAssertEqual(dock.group(containing: .tab(retained.id))?.id, gitGroup.id)
    }

    func testCompositionSeparatesOuterSelectionFromMemberVisibilityAndCommands() throws {
        let window = workspaceApplication.makeWindow()
        defer { window.windowClosed() }
        let project = Project(customDirectory: "/fixture/composition commands", layout: window.dockLayout)
        window.projects = [project]
        window.selectProject(id: project.id)
        let dock = project.dock

        XCTAssertTrue(dock.compose(.git, with: .files))
        let composition = try XCTUnwrap(dock.composition(containing: .files))
        let outer = DockItem.composition(composition.id)
        window.showPanel(.files)
        XCTAssertEqual(dock.activeGroup?.selected, outer)
        XCTAssertEqual(dock.activeMember, .files)
        XCTAssertTrue(dock.isMemberVisible(.files))
        XCTAssertTrue(dock.isMemberVisible(.git))

        XCTAssertTrue(dock.setMemberCollapsed(.git, in: composition.id, collapsed: true))
        XCTAssertFalse(dock.isMemberVisible(.git))
        XCTAssertEqual(dock.activeMember, .files, "Hiding another member keeps the active tool")
        XCTAssertFalse(dock.setMemberCollapsed(.files, in: composition.id, collapsed: true),
                       "The last visible member cannot be hidden")

        window.showPanel(.git)
        XCTAssertEqual(dock.activeGroup?.selected, outer)
        XCTAssertEqual(dock.activeMember, .git)
        XCTAssertTrue(dock.isMemberVisible(.git))
        XCTAssertEqual(dock.composition(containing: .git)?.id, composition.id)

        XCTAssertTrue(dock.setMemberCollapsed(.git, in: composition.id, collapsed: true))
        XCTAssertEqual(dock.activeMember, .files)
        XCTAssertTrue(dock.setMemberCollapsed(.git, in: composition.id, collapsed: false))
        XCTAssertEqual(dock.activeMember, .files, "Expanding a member is not activation")

        window.closePanel(.files, in: project)
        XCTAssertEqual(dock.activeGroup?.selected, outer,
                       "A stale standalone close target cannot close its new outer composition")
        window.closeActivePanelOrWindow()
        XCTAssertNil(dock.group(containing: outer))
        XCTAssertNil(dock.group(containing: .files))
        XCTAssertNil(dock.group(containing: .git))
        XCTAssertTrue(window.selectedProject === project)
        window.showPanel(.git)
        XCTAssertEqual(dock.activeGroup?.selected, .git)
        XCTAssertNil(dock.composition(containing: .git))
    }

    func testDisbandToolCompositionIsOneLayoutCommitAndLeavesProjectCollapseLocal() throws {
        let layout = DockWindowLayout()
        let first = DockWorkspaceModel(layout: layout)
        let second = DockWorkspaceModel(layout: layout)
        var commits = 0
        first.onSnapshotChange = { commits += 1 }

        XCTAssertTrue(first.compose(.files, with: .git))
        let composition = try XCTUnwrap(first.composition(containing: .git))
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(second.composition(containing: .git)?.id, composition.id)
        first.select(.git)
        XCTAssertTrue(first.setMemberCollapsed(.files, in: composition.id, collapsed: true))
        XCTAssertTrue(first.isMemberCollapsed(.files, in: composition.id))
        XCTAssertFalse(second.isMemberCollapsed(.files, in: composition.id))

        XCTAssertTrue(first.disband(composition.id))
        XCTAssertEqual(commits, 2, "Collapse and member activation are not layout commits")
        XCTAssertNil(second.composition(containing: .git))
        XCTAssertNotNil(first.group(containing: .git))
        XCTAssertNotNil(first.group(containing: .files))
        XCTAssertFalse(first.disband(composition.id))
        XCTAssertEqual(commits, 2)
    }

    func testCompositionMemberFocusPreservesOuterSelectionAndMovingKeepsMembership() throws {
        let dock = DockWorkspaceModel(layout: DockWindowLayout())
        XCTAssertTrue(dock.compose(.git, with: .files))
        let composition = try XCTUnwrap(dock.composition(containing: .git))
        let outer = DockItem.composition(composition.id)
        let origin = try XCTUnwrap(dock.group(containing: outer))
        let destination = try XCTUnwrap(dock.root.groups.first { $0.isVacant })
        let siblingTab = DockItem.tab(UUID())
        XCTAssertTrue(dock.place(siblingTab, in: origin.id))
        XCTAssertTrue(dock.root.group(id: destination.id)?.isVacant == true)
        dock.select(outer, extending: .toggle)
        XCTAssertEqual(Set(dock.selection(in: origin.id)), [outer, siblingTab])
        dock.select(.git)
        XCTAssertEqual(dock.activeMember, .git)
        XCTAssertEqual(Set(dock.selection(in: origin.id)), [outer, siblingTab])

        XCTAssertTrue(dock.move(outer, into: destination.id, items: [outer]))
        XCTAssertEqual(dock.group(containing: .files)?.id, destination.id)
        XCTAssertEqual(dock.group(containing: .git)?.id, destination.id)
        XCTAssertEqual(dock.group(containing: siblingTab)?.id, origin.id)
        XCTAssertEqual(dock.composition(containing: .git), composition)
        XCTAssertEqual(dock.activeMember, .git)
    }

    func testEnteringWorkCompositionChoosesVisibleWorkBeforeRevealingRecentFoldedWork() throws {
        let project = Project(customDirectory: "/fixture/stack navigation", layout: .init())
        project.newBrowserTab(initialFocus: .none)
        let first = try XCTUnwrap(project.selectedTab)
        project.newBrowserTab(initialFocus: .none)
        let second = try XCTUnwrap(project.selectedTab)
        let firstItem = DockItem.tab(first.id)
        let secondItem = DockItem.tab(second.id)
        let dock = project.dock
        XCTAssertTrue(dock.compose(secondItem, with: firstItem))
        let stack = try XCTUnwrap(dock.composition(containing: firstItem))
        XCTAssertTrue(dock.compose(.files, with: stack.item))
        let stackGroup = try XCTUnwrap(dock.group(containing: stack.item))
        var snapshots = 0
        project.onSnapshotChange = { snapshots += 1 }
        project.selectTab(second.id)
        XCTAssertTrue(dock.setMemberCollapsed(secondItem, in: stack.id, collapsed: true))
        XCTAssertFalse(dock.activateVisibleMember(secondItem, in: stackGroup.id))
        XCTAssertFalse(dock.activateVisibleMember(stack.item, in: stackGroup.id))

        project.selectPanel(.git)
        project.selectPanel(stack.item)
        XCTAssertEqual(dock.activeMember, firstItem)
        XCTAssertEqual(project.selectedTabID, first.id)
        XCTAssertTrue(dock.isMemberCollapsed(secondItem, in: stack.id))

        XCTAssertTrue(dock.setMemberCollapsed(firstItem, in: stack.id, collapsed: true))
        project.selectPanel(stack.item, extending: .replace)
        XCTAssertEqual(dock.activeMember, .files, "Clicking the active stack must not steal input from Files")
        project.selectPanel(.git)
        dock.select(stack.item, activating: false)
        XCTAssertEqual(dock.activeMember, .git)
        XCTAssertTrue(dock.isMemberCollapsed(firstItem, in: stack.id))
        project.selectPanel(stack.item)
        XCTAssertEqual(dock.activeMember, firstItem)
        XCTAssertFalse(dock.isMemberCollapsed(firstItem, in: stack.id))
        XCTAssertTrue(dock.isMemberCollapsed(secondItem, in: stack.id))
        XCTAssertTrue(dock.setMemberCollapsed(firstItem, in: stack.id, collapsed: true))
        project.selectPanel(stack.item)
        XCTAssertEqual(dock.activeMember, firstItem, "An explicit work command may restore work in the active stack")
        XCTAssertEqual(snapshots, 0, "Reentering displayed content must not write the layout")
    }

    func testCompositionAlwaysStacksAndFoldingReturnsTheBodyHeight() throws {
        let composition = DockComposition(members: [.files, .git], fraction: 0.67)
        for scale in [0.8, 1.0, 1.5, 2.0] {
            let metrics = DockMetrics(scale: scale)
            let wide = CGRect(x: 0, y: 0, width: 1000 * scale, height: 420 * scale)
            let narrow = CGRect(x: 0, y: 0, width: 160 * scale, height: 420 * scale)
            let opened = DockCompositionLayout(composition, in: wide, metrics: metrics, collapsed: [])
            let narrowed = DockCompositionLayout(composition, in: narrow, metrics: metrics, collapsed: [])
            XCTAssertEqual(opened.fraction, 0.67, accuracy: 0.0001)
            XCTAssertEqual(narrowed.fraction, opened.fraction)
            XCTAssertEqual(opened.members.map { $0.body.width }, [wide.width, wide.width])
            XCTAssertEqual(narrowed.members.map { $0.body.height }, opened.members.map { $0.body.height })
            let divider = try XCTUnwrap(opened.dividers.first)
            XCTAssertTrue(divider.resizable)
            XCTAssertTrue(try XCTUnwrap(narrowed.dividers.first).resizable)
            XCTAssertTrue(opened.hitFrame(for: divider).contains(CGPoint(x: divider.frame.midX, y: divider.frame.midY - 2)))
            XCTAssertFalse(opened.members[0].body.intersects(opened.members[1].body))

            let folded = DockCompositionLayout(composition, in: narrow, metrics: metrics, collapsed: [.git])
            XCTAssertFalse(folded.dividers.contains(where: \.resizable))
            XCTAssertTrue(folded.members[1].body.isEmpty)
            XCTAssertEqual(folded.members[1].header.height, metrics.headerHeight, accuracy: 0.0001)
            XCTAssertEqual(folded.members[0].body.height, folded.available, accuracy: 0.0001)
            XCTAssertEqual(folded.members[1].header.maxY, narrow.maxY, accuracy: 0.0001)

            let preview = DockCompositionLayout(composition, in: narrow, metrics: metrics,
                                                preview: 0.32, collapsed: [])
            XCTAssertEqual(preview.fraction, 0.32, accuracy: 0.0001)
            XCTAssertEqual(composition.fraction, 0.67)
            XCTAssertEqual(opened.fraction(from: composition.fraction, after: 9000), opened.fractionRange.upperBound)

            let tab = DockItem.tab(UUID())
            let third = DockComposition(members: [.files, .git, tab])
            let partial = DockCompositionLayout(third, in: wide, metrics: metrics, collapsed: [tab])
            XCTAssertFalse(partial.dividers.contains(where: \.resizable))
        }
    }

    func testHiddenStackTitleRowsGiveBackSpaceAndFoldedRowsKeepDisclosure() throws {
        let editor = DockItem.tab(UUID())
        let members: [DockItem] = [.files, editor, .git]
        for count in 2...members.count {
            let items = Array(members.prefix(count))
            for scale: CGFloat in [0.8, 1, 1.5, 2] {
                let metrics = DockMetrics(scale: scale)
                for mask in 0..<(1 << count) {
                    let hidden = items.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil }
                    let composition = DockComposition(members: items, hiddenTitles: hidden)
                    for foldMask in 0..<((1 << count) - 1) {
                        let folded = Set(items.enumerated().compactMap { foldMask & (1 << $0.offset) != 0 ? $0.element : nil })
                        for height: CGFloat in [0, 1, 23, 610] {
                            let bounds = CGRect(x: 17, y: 23, width: 210, height: height)
                            let layout = DockCompositionLayout(composition, in: bounds, metrics: metrics, collapsed: folded)
                            let rects = layout.members.flatMap { [$0.header, $0.body] } + layout.dividers.map(\.frame)
                            XCTAssertEqual(rects.reduce(0) { $0 + $1.height }, height, accuracy: 0.001)
                            for rect in rects {
                                XCTAssertGreaterThanOrEqual(rect.minY, bounds.minY)
                                XCTAssertLessThanOrEqual(rect.maxY, bounds.maxY + 0.001)
                            }
                            for member in layout.members {
                                if folded.contains(member.id) { XCTAssertTrue(member.body.isEmpty) }
                                if height == 610 {
                                    let hasTitle = folded.contains(member.id) || !hidden.contains(member.id)
                                    XCTAssertEqual(member.header.height, hasTitle ? metrics.headerHeight : 0, accuracy: 0.001)
                                    XCTAssertEqual(member.body.isEmpty, folded.contains(member.id))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testProjectCompositionTitleEditsDoNotLeakIntoWindowOwnedTools() throws {
        let layout = DockWindowLayout()
        let editing = DockWorkspaceModel(layout: layout)
        let sibling = DockWorkspaceModel(layout: layout)
        XCTAssertTrue(editing.compose(.files, with: .git))
        let shared = try XCTUnwrap(editing.composition(containing: .git))
        let editor = DockItem.tab(UUID())
        editing.syncTabs([try XCTUnwrap(editor.tabID)], near: nil)
        XCTAssertTrue(editing.compose(editor, with: shared.item))
        let local = try XCTUnwrap(editing.composition(containing: editor))
        XCTAssertTrue(editing.setMemberTitleHidden(true, for: .git, in: local.id))
        XCTAssertEqual(editing.composition(containing: editor)?.hiddenTitles, [.git])
        XCTAssertNil(sibling.composition(containing: .git)?.hiddenTitles)
        XCTAssertTrue(layout.root.hasValidWindowGroups)
    }

    func testOnlyMarkedSingleTabDropEmbedsAndCancelledOrStaleIntentNeverMoves() throws {
        let frame = CGRect(x: 100, y: 120, width: 1120, height: 640)
        func project() -> Project { Project(customDirectory: "/fixture/marked dock drop", layout: .init()) }
        func target(_ dock: DockWorkspaceModel, tool: DockItem) throws -> DockLayout.Pane {
            try XCTUnwrap(DockLayout(dock.root, in: frame).panes.first(where: { $0.group.contains(tool) }))
        }
        do {
            let p = project()
            let dock = p.dock
            let destination = try target(dock, tool: .git)
            let body = destination.frame.divided(atDistance: DockMetrics.standard.headerHeight, from: .minYEdge).remainder
            let drag = DockTabDragCoordinator()
            drag.setRootFrame(frame)
            drag.begin(.files, dock: dock)
            let outside = CGPoint(x: body.midX, y: body.minY + body.height * 0.34)
            drag.update(.files, at: outside, dock: dock)
            let marker = try XCTUnwrap(drag.position?.embeddingTarget)
            XCTAssertNil(drag.position?.embedding)
            XCTAssertEqual(marker.frame.midX, body.midX, accuracy: 0.001)
            let point = CGPoint(x: marker.frame.midX, y: marker.frame.midY)
            drag.update(.files, at: point, dock: dock)
            XCTAssertEqual(drag.position?.embedding, marker)
            XCTAssertTrue(drag.finish(project: p, at: point))
            XCTAssertFalse(drag.finish(project: p))
            XCTAssertEqual(dock.composition(containing: .git)?.members, [.git, .files])
            XCTAssertEqual(dock.root.groups.flatMap(\.items).compactMap(\.compositionID).count, 1)
        }
        for invalidation in 0..<6 {
            let p = project()
            let dock = p.dock
            let destination = try target(dock, tool: .git)
            var otherTab: DockItem?
            if invalidation >= 4 {
                let insertedTab = DockItem.tab(UUID())
                otherTab = insertedTab
                dock.syncTabs([try XCTUnwrap(insertedTab.tabID)], near: nil)
                XCTAssertTrue(dock.place(insertedTab, in: destination.id))
                dock.select(.git)
            }
            let body = destination.frame.divided(atDistance: DockMetrics.standard.headerHeight, from: .minYEdge).remainder
            let drag = DockTabDragCoordinator()
            drag.setRootFrame(frame)
            drag.begin(.files, dock: dock)
            drag.update(.files, at: CGPoint(x: body.midX, y: body.midY), dock: dock)
            let marker = try XCTUnwrap(drag.position?.embeddingTarget)
            let point = CGPoint(x: marker.frame.midX, y: marker.frame.midY)
            // The last case never hovered the marker before its owning tab changed.
            if invalidation != 5 { drag.update(.files, at: point, dock: dock) }
            switch invalidation {
            case 0: drag.cancel()
            case 1: drag.setRootFrame(frame.offsetBy(dx: 1, dy: 0))
            case 2: dock.toggleSide(.right)
            case 3: XCTAssertFalse(drag.finish(project: project()))
            default: dock.select(try XCTUnwrap(otherTab))
            }
            let unchanged = dock.root
            XCTAssertFalse(drag.finish(project: p, at: point))
            XCTAssertEqual(dock.root, unchanged)
        }

        let ordinary = project()
        let destination = try target(ordinary.dock, tool: .git)
        let body = destination.frame.divided(atDistance: DockMetrics.standard.headerHeight, from: .minYEdge).remainder
        let drag = DockTabDragCoordinator()
        drag.setRootFrame(frame)
        drag.begin(.files, dock: ordinary.dock)
        drag.update(.files, at: CGPoint(x: body.midX, y: body.minY + body.height * 0.34), dock: ordinary.dock)
        XCTAssertNil(drag.position?.embedding)
        XCTAssertNil(drag.position?.edge)
        XCTAssertFalse(drag.finish(project: ordinary))
        XCTAssertEqual(ordinary.dock.group(containing: .git)?.items, [.git, .files])
        XCTAssertNil(ordinary.dock.composition(containing: .git))

        let edgeSplit = project()
        let edgeDestination = try target(edgeSplit.dock, tool: .files)
        let edgePoint = CGPoint(x: edgeDestination.frame.midX, y: edgeDestination.frame.midY)
        drag.begin(.git, dock: edgeSplit.dock)
        drag.update(.git, at: edgePoint, dock: edgeSplit.dock)
        let farLeft = CGPoint(x: edgeDestination.frame.minX + 2, y: edgeDestination.frame.midY)
        drag.update(.git, at: farLeft, dock: edgeSplit.dock)
        XCTAssertEqual(drag.position?.edge, .left)
        XCTAssertFalse(drag.finish(project: edgeSplit, at: farLeft))
        XCTAssertNil(edgeSplit.dock.composition(containing: .git))
        guard case .split(let outer) = edgeSplit.dock.root else { return XCTFail("Ordinary left split was lost") }
        XCTAssertEqual(outer.axis, .horizontal)
        XCTAssertTrue(outer.first.groups.contains(where: { $0.items == [.git] }) ||
                      edgeSplit.dock.root.groups.first?.items == [.git])

        let unpreviewed = project()
        let right = try target(unpreviewed.dock, tool: .git)
        let rightBody = right.frame.divided(atDistance: DockMetrics.standard.headerHeight, from: .minYEdge).remainder
        let firstMarker = try XCTUnwrap(DockTabDragCoordinator.EmbeddingTarget.inBody(
            rightBody, target: .git, headerHeight: DockMetrics.standard.headerHeight))
        drag.begin(.files, dock: unpreviewed.dock)
        XCTAssertNil(drag.position)
        XCTAssertFalse(drag.finish(project: unpreviewed, at: CGPoint(x: firstMarker.frame.midX, y: firstMarker.frame.midY)))
        XCTAssertEqual(unpreviewed.dock.group(containing: .git)?.items, [.git, .files],
                       "A marker first computed at mouse-up cannot change the existing merge")

        let multiple = project()
        let left = try target(multiple.dock, tool: .files)
        let extraTab = DockItem.tab(UUID())
        XCTAssertTrue(multiple.dock.place(extraTab, in: left.id))
        let rightOfMultiple = try target(multiple.dock, tool: .git)
        multiple.dock.select(.files)
        multiple.dock.select(extraTab, extending: .toggle)
        XCTAssertEqual(Set(multiple.dock.commandTargets(for: .files)), [.files, extraTab])
        drag.begin(.files, dock: multiple.dock)
        let middle = CGPoint(x: rightOfMultiple.frame.midX, y: rightOfMultiple.frame.midY)
        drag.update(.files, at: middle, dock: multiple.dock)
        XCTAssertNil(try XCTUnwrap(drag.position).embeddingTarget)
        XCTAssertNil(try XCTUnwrap(drag.position).edge)
        XCTAssertFalse(drag.finish(project: multiple, at: middle))
        XCTAssertEqual(Set(try XCTUnwrap(multiple.dock.group(containing: .git)).items), [.files, .git, extraTab])
    }

    func testPluginCenterFiltersTheCatalogAndKeepsDetailsOnAMatchingEntry() throws {
        let center = PluginCenterPresentation()
        let pdf = try XCTUnwrap(center.matches.first { $0.page == .preview(.pdf) })
        center.preferredEntryID = pdf.id
        XCTAssertEqual(center.selectedEntry(in: center.matches)?.id, pdf.id)

        center.category = .previews
        center.search = "  BAILEY.PREVIEW.PDF\n"
        XCTAssertEqual(center.matches.map(\.id), [pdf.id])
        center.category = .utilities
        XCTAssertTrue(center.matches.isEmpty)
        XCTAssertNil(center.selectedEntry(in: center.matches))
        center.search = ""
        XCTAssertEqual(center.matches.map(\.page), [.portForwarding, .notifications])
        XCTAssertEqual(center.selectedEntry(in: center.matches)?.page, .portForwarding)

        center.category = .all
        center.search = pdf.detail
        XCTAssertEqual(center.matches.map(\.id), [pdf.id])
        center.search = ""
        XCTAssertEqual(center.selectedEntry(in: center.matches)?.id, pdf.id)

        center.reset()
        XCTAssertEqual(center.matches.map(\.page), SettingsPage.builtInExtensionPages)
        XCTAssertEqual(center.selectedEntry(in: center.matches)?.page, .preview(.markdown))
    }

    func testPluginCenterKeepsOneIndependentTabPerProjectAndRestoresItsPlacement() throws {
        let manager = workspaceApplication.makeWindow()
        let otherWindow = workspaceApplication.makeWindow()
        defer { manager.windowClosed(); otherWindow.windowClosed() }
        let first = Project(customDirectory: "/fixture/first", layout: manager.dockLayout)
        let second = Project(customDirectory: "/fixture/second", layout: manager.dockLayout)
        manager.projects = [first, second]
        manager.selectProject(id: first.id)
        let gitGroup = try XCTUnwrap(first.dock.group(containing: .git))
        let pluginTab = try XCTUnwrap(manager.openPluginCenter())
        let plugin = try XCTUnwrap(first.builtinTab(.plugins))
        XCTAssertTrue(pluginTab === plugin)
        guard case .plugins(let firstPresentation) = plugin.content else {
            return XCTFail("The project owns the plugin presentation")
        }
        firstPresentation.search = "PDF"
        XCTAssertTrue(first.movePanels(.tab(plugin.id), into: gitGroup.id))
        first.selectPanel(.git)
        XCTAssertTrue(manager.openPluginCenter() === plugin)
        XCTAssertEqual(first.dock.activeGroup?.selected, .tab(plugin.id))
        XCTAssertEqual(first.dock.group(containing: .tab(plugin.id))?.id, gitGroup.id)
        XCTAssertNil(second.builtinTab(.plugins))

        manager.selectProject(id: second.id)
        let secondPlugin = try XCTUnwrap(manager.openPluginCenter())
        XCTAssertTrue(secondPlugin !== plugin)
        XCTAssertTrue(second.builtinTab(.plugins) === secondPlugin)
        guard case .plugins(let secondPresentation) = secondPlugin.content else {
            return XCTFail("Each project owns an independent plugin presentation")
        }
        XCTAssertTrue(secondPresentation.search.isEmpty)
        manager.selectProject(id: first.id)
        XCTAssertTrue(manager.openPluginCenter() === plugin)

        let data = try JSONEncoder().encode(manager.makeWindowSnapshot().snapshot)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertTrue(otherWindow.restore(from: snapshot, histories: [:]))
        let restoredFirst = try XCTUnwrap(otherWindow.selectedProject)
        let restoredPlugin = try XCTUnwrap(restoredFirst.builtinTab(.plugins))
        XCTAssertEqual(restoredFirst.dock.group(containing: .tab(restoredPlugin.id))?.selected, .tab(restoredPlugin.id))
        XCTAssertEqual(restoredFirst.dock.group(containing: .tab(restoredPlugin.id))?.id,
                       restoredFirst.dock.group(containing: .git)?.id)

        manager.selectProject(id: second.id)
        XCTAssertTrue(second.builtinTab(.plugins) === secondPlugin)
        manager.closePanel(.tab(secondPlugin.id), in: second)
        XCTAssertNil(second.builtinTab(.plugins))
        XCTAssertEqual(manager.projects.count, 2)
    }

    func testSettingsKeepsOneTabPerProjectAndRestoresAsOrdinaryWork() throws {
        let manager = workspaceApplication.makeWindow()
        let otherWindow = workspaceApplication.makeWindow()
        defer { manager.windowClosed(); otherWindow.windowClosed() }
        let project = Project(customDirectory: "/fixture/first", layout: manager.dockLayout)
        let otherProject = Project(customDirectory: "/fixture/second", layout: manager.dockLayout)
        manager.projects = [project, otherProject]
        manager.selectProject(id: project.id)
        let settings = try XCTUnwrap(manager.openSettings())
        settings.navigate(to: .git)
        let settingsTab = try XCTUnwrap(project.builtinTab(.settings))
        let gitGroup = try XCTUnwrap(project.dock.group(containing: .git))
        let settingsItem = DockItem.tab(settingsTab.id)
        XCTAssertTrue(project.movePanels(settingsItem, into: gitGroup.id, edge: .bottom))
        XCTAssertTrue(project.dock.compose(settingsItem, with: .git))
        let stack = try XCTUnwrap(project.dock.composition(containing: settingsItem))
        XCTAssertTrue(project.dock.setMemberCollapsed(settingsItem, in: stack.id, collapsed: true))
        XCTAssertFalse(manager.isSettingsActive)
        XCTAssertTrue(manager.openSettings() === settings)
        XCTAssertTrue(manager.openSettings() === settings)
        XCTAssertTrue(manager.isSettingsActive)
        XCTAssertFalse(project.dock.isMemberCollapsed(settingsItem, in: stack.id))
        XCTAssertEqual(project.dock.composition(containing: settingsItem)?.members, [.git, settingsItem])
        XCTAssertTrue(project.dock.workEntries.contains { $0.id == stack.item })
        XCTAssertNil(otherProject.builtinTab(.settings))

        let snapshot = try JSONDecoder().decode(SessionSnapshot.self,
            from: JSONEncoder().encode(manager.makeWindowSnapshot().snapshot))
        XCTAssertTrue(otherWindow.restore(from: snapshot, histories: [:]))
        let restoredProject = try XCTUnwrap(otherWindow.selectedProject)
        let restoredSettingsTab = try XCTUnwrap(restoredProject.builtinTab(.settings))
        XCTAssertNotEqual(restoredSettingsTab.id, settingsTab.id)
        XCTAssertEqual(restoredProject.dock.composition(containing: .tab(restoredSettingsTab.id))?.members,
                       [.git, .tab(restoredSettingsTab.id)])
        guard case .settings(let restoredSettings) = restoredSettingsTab.content else {
            return XCTFail("Restoration must retain the built-in tab kind")
        }
        XCTAssertEqual(restoredSettings.selectedPage, .general, "Settings page history is not session-snapshot state")

        manager.selectProject(id: otherProject.id)
        let secondSettings = try XCTUnwrap(manager.openSettings())
        XCTAssertTrue(secondSettings !== settings)
        let secondSettingsTab = try XCTUnwrap(otherProject.builtinTab(.settings))
        XCTAssertTrue(manager.openSettings() === secondSettings)
        manager.closePanel(.tab(secondSettingsTab.id), in: otherProject)
        XCTAssertNil(otherProject.builtinTab(.settings))
        let reopenedSettings = try XCTUnwrap(manager.openSettings())
        XCTAssertTrue(reopenedSettings !== secondSettings)
        XCTAssertEqual(reopenedSettings.selectedPage, .general)
        manager.selectProject(id: project.id)
        XCTAssertTrue(manager.openSettings() === settings)
    }

    func testWindowCommandsCreateAndCloseWorkTabsWithoutAProject() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        XCTAssertNil(manager.selectedProject)
        manager.newSession()
        manager.newBrowserTab()
        XCTAssertTrue(manager.projects.isEmpty)
        XCTAssertTrue(manager.canSwitchRecentTabs)
        XCTAssertTrue(manager.hasSelectedBrowser)
        manager.closeActivePanelOrWindow()
        XCTAssertFalse(manager.hasSelectedBrowser)
        XCTAssertTrue(manager.canClearActiveTerminal)
        XCTAssertFalse(manager.isClosed)
        XCTAssertTrue(manager.projects.isEmpty)
    }

    func testNewTerminalUsesTheActiveBuiltInTabGroup() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let settings = try XCTUnwrap(manager.openSettings())
        let settingsTab = try XCTUnwrap(manager.windowTabs.builtinTab(.settings))
        let settingsGroup = try XCTUnwrap(manager.windowTabs.dock.group(containing: .tab(settingsTab.id)))
        XCTAssertEqual(manager.windowTabs.selectedTabID, settingsTab.id)
        XCTAssertTrue(manager.isSettingsActive)

        manager.newSession()
        let settingsTerminal = try XCTUnwrap(manager.windowTabs.selectedTab)
        XCTAssertEqual(manager.windowTabs.dock.group(containing: .tab(settingsTerminal.id))?.id, settingsGroup.id)
        XCTAssertEqual(manager.windowTabs.dock.activeGroup?.selected, .tab(settingsTerminal.id))
        XCTAssertFalse(manager.isSettingsActive)
        guard case .settings = settingsTab.content else { return XCTFail("Settings must remain an ordinary tab") }
        XCTAssertEqual(settings.selectedPage, .general)

        let plugin = try XCTUnwrap(manager.openPluginCenter())
        let pluginGroup = try XCTUnwrap(manager.windowTabs.dock.group(containing: .tab(plugin.id)))
        XCTAssertEqual(manager.windowTabs.selectedTabID, plugin.id)
        guard case .plugins(let presentation) = plugin.content else {
            return XCTFail("The plugin center must remain an ordinary tab")
        }
        presentation.search = "PDF"
        manager.newSession()
        let pluginTerminal = try XCTUnwrap(manager.windowTabs.selectedTab)
        XCTAssertEqual(manager.windowTabs.dock.group(containing: .tab(pluginTerminal.id))?.id, pluginGroup.id)
        XCTAssertEqual(manager.windowTabs.dock.activeGroup?.selected, .tab(pluginTerminal.id))
        XCTAssertTrue(manager.windowTabs.builtinTab(.settings) === settingsTab)
        XCTAssertTrue(manager.windowTabs.builtinTab(.plugins) === plugin)
        guard case .plugins(let retainedPresentation) = try XCTUnwrap(manager.windowTabs.builtinTab(.plugins)).content
        else { return XCTFail("Creating a terminal must not replace plugin state") }
        XCTAssertEqual(retainedPresentation.search, "PDF")
    }

    func testSettingsOnAnEmptyWorkspaceDoesNotOpenAProjectOrCloseTheWindow() throws {
        let manager = workspaceApplication.makeWindow()
        let otherWindow = workspaceApplication.makeWindow()
        defer { manager.windowClosed(); otherWindow.windowClosed() }
        let settings = try XCTUnwrap(manager.openSettings())
        let settingsTab = try XCTUnwrap(manager.windowTabs.builtinTab(.settings))
        XCTAssertTrue(manager.openSettings() === settings)
        XCTAssertTrue(manager.windowTabs.builtinTab(.settings) === settingsTab)
        XCTAssertTrue(manager.projects.isEmpty)
        XCTAssertTrue(manager.isSettingsActive)
        let pluginTab = try XCTUnwrap(manager.openPluginCenter())
        XCTAssertTrue(manager.openPluginCenter() === pluginTab)
        XCTAssertNotEqual(pluginTab.id, settingsTab.id)
        XCTAssertEqual(manager.windowTabs.tabs.filter { $0.content.builtinKind != nil }.count, 2)
        XCTAssertFalse(manager.isSettingsActive)

        let foreignSpace = try XCTUnwrap(otherWindow.selectedSpace)
        manager.showSpaceSettings(.init(window: otherWindow.settingsIdentity, space: foreignSpace.id))
        XCTAssertEqual(settings.selectedPage, .general)
        let ownSpace = try XCTUnwrap(manager.selectedSpace)
        let target = WorkspaceApplication.SpaceSettingsTarget(window: manager.settingsIdentity, space: ownSpace.id)
        manager.showSpaceSettings(target)
        XCTAssertTrue(manager.isSettingsActive)
        XCTAssertEqual(settings.selectedPage, .space(target))
        settings.goBack()
        XCTAssertEqual(settings.selectedPage, .spaces)
        settings.goForward()
        XCTAssertEqual(settings.selectedPage, .space(target))
    }

    func testRemovingSpaceInvalidatesEveryProjectSettingsHistoryAndDraftWaitsForLastVisibleView() async throws {
        let manager = workspaceApplication.makeWindow()
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        defer { window.close() }

        let firstProject = Project(customDirectory: "/fixture/settings-space-first", layout: manager.dockLayout)
        let secondProject = Project(customDirectory: "/fixture/settings-space-second", layout: manager.dockLayout)
        manager.projects = [firstProject, secondProject]
        manager.selectProject(id: firstProject.id)
        let committedTarget = try XCTUnwrap(manager.addSpaceForSettings())
        manager.updateSpace(committedTarget.space, name: "Shared Space")
        let firstSettings = try XCTUnwrap(manager.openSettings())
        firstSettings.openSpace(committedTarget)
        manager.selectProject(id: secondProject.id)
        let secondSettings = try XCTUnwrap(manager.openSettings())
        secondSettings.openSpace(committedTarget)
        XCTAssertFalse(firstSettings === secondSettings)
        XCTAssertEqual(firstSettings.selectedPage, .space(committedTarget))
        XCTAssertEqual(secondSettings.selectedPage, .space(committedTarget))

        let removed = await manager.removeSpace(committedTarget.space)
        XCTAssertTrue(removed)
        XCTAssertNil(manager.space(withID: committedTarget.space))
        XCTAssertEqual(firstSettings.selectedPage, .spaces)
        XCTAssertEqual(secondSettings.selectedPage, .spaces)
        XCTAssertFalse(firstSettings.historyEntries(.back).contains { $0.title == "Shared Space" })
        XCTAssertFalse(firstSettings.historyEntries(.forward).contains { $0.title == "Shared Space" })
        XCTAssertFalse(secondSettings.historyEntries(.back).contains { $0.title == "Shared Space" })
        XCTAssertFalse(secondSettings.historyEntries(.forward).contains { $0.title == "Shared Space" })

        let draftTarget = try XCTUnwrap(manager.addSpaceForSettings())
        let draftName = try XCTUnwrap(manager.space(withID: draftTarget.space)?.displayName)
        firstSettings.openSpace(draftTarget)
        manager.selectProject(id: secondProject.id)
        let activeSecondSettings = try XCTUnwrap(manager.openSettings())
        XCTAssertTrue(activeSecondSettings === secondSettings)
        secondSettings.openSpace(draftTarget)
        workspaceApplication.discardUneditedSpaceDraft(draftTarget)
        XCTAssertNotNil(manager.space(withID: draftTarget.space),
                         "Another visible project Settings tab still presents the shared provisional Space")

        _ = try XCTUnwrap(manager.openPluginCenter())
        workspaceApplication.discardUneditedSpaceDraft(draftTarget)
        XCTAssertNil(manager.space(withID: draftTarget.space), "Hiding the final Settings presentation discards the draft")
        XCTAssertEqual(firstSettings.selectedPage, .spaces)
        XCTAssertEqual(secondSettings.selectedPage, .spaces)
        XCTAssertFalse(firstSettings.historyEntries(.back).contains { $0.title == draftName })
        XCTAssertFalse(secondSettings.historyEntries(.back).contains { $0.title == draftName })
    }

    func testBuiltInTabsStackWithWindowToolsAndRestoreAsOrdinaryTabs() throws {
        let manager = workspaceApplication.makeWindow()
        let restored = workspaceApplication.makeWindow()
        defer { manager.windowClosed(); restored.windowClosed() }
        _ = try XCTUnwrap(manager.openSettings())
        let settingsTab = try XCTUnwrap(manager.windowTabs.builtinTab(.settings))
        let pluginTab = try XCTUnwrap(manager.openPluginCenter())
        let settingsItem = DockItem.tab(settingsTab.id)
        let pluginItem = DockItem.tab(pluginTab.id)
        XCTAssertTrue(manager.windowTabs.dock.compose(settingsItem, with: .git))
        let stack = try XCTUnwrap(manager.windowTabs.dock.composition(containing: settingsItem))
        XCTAssertTrue(manager.windowTabs.dock.compose(pluginItem, with: stack.item))
        XCTAssertEqual(manager.windowTabs.dock.workEntries.first(where: { $0.id == stack.item })?.tabIDs,
                       [settingsTab.id, pluginTab.id])
        XCTAssertTrue(manager.dockLayout.root.hasValidWindowGroups)
        let data = try JSONEncoder().encode(manager.makeWindowSnapshot().snapshot)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertTrue(restored.restore(from: snapshot, histories: [:]))
        let restoredSettings = try XCTUnwrap(restored.windowTabs.builtinTab(.settings))
        let restoredPlugin = try XCTUnwrap(restored.windowTabs.builtinTab(.plugins))
        let saved = try XCTUnwrap(restored.windowTabs.dock.composition(containing: .tab(restoredPlugin.id)))
        XCTAssertEqual(saved.id, stack.id)
        XCTAssertEqual(saved.members, [.git, .tab(restoredSettings.id), .tab(restoredPlugin.id)])
        XCTAssertNotEqual(restoredSettings.id, settingsTab.id)
        XCTAssertNotEqual(restoredPlugin.id, pluginTab.id)
        XCTAssertTrue(restored.windowTabs.dock.detach(.tab(restoredPlugin.id), from: saved.id))
        restored.closePanel(.tab(restoredPlugin.id), in: restored.windowTabs)
        XCTAssertNil(restored.windowTabs.builtinTab(.plugins))
        XCTAssertNotNil(restored.windowTabs.builtinTab(.settings))
        XCTAssertEqual(restored.windowTabs.dock.composition(containing: .tab(restoredSettings.id))?.members,
                       [.git, .tab(restoredSettings.id)])
        XCTAssertTrue(restored.dockLayout.root.hasValidWindowGroups)
    }

    func testClosingAndReopeningProjectlessPluginUsesTheOrdinaryTabPath() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let plugin = try XCTUnwrap(manager.openPluginCenter())
        let pluginID = plugin.id
        XCTAssertTrue(manager.windowTabs.selectedTab === plugin)
        XCTAssertTrue(manager.windowTabs.dock.workEntries.contains { $0.id == .tab(pluginID) })
        XCTAssertTrue(manager.projects.isEmpty)
        let originalGroup = try XCTUnwrap(manager.windowTabs.dock.group(containing: .tab(pluginID)))

        manager.closePanel(.tab(pluginID), in: manager.windowTabs)
        XCTAssertNil(manager.windowTabs.builtinTab(.plugins))
        XCTAssertTrue(manager.projects.isEmpty)
        XCTAssertTrue(manager.reopenLastClosed())
        let reopened = try XCTUnwrap(manager.windowTabs.builtinTab(.plugins))
        XCTAssertNotEqual(reopened.id, pluginID)
        XCTAssertTrue(manager.windowTabs.selectedTab === reopened)
        XCTAssertEqual(manager.windowTabs.dock.group(containing: .tab(reopened.id))?.id, originalGroup.id)
        manager.closePanel(.tab(reopened.id), in: manager.windowTabs)
        let existing = try XCTUnwrap(manager.openPluginCenter())
        XCTAssertTrue(manager.reopenLastClosed())
        XCTAssertEqual(manager.windowTabs.tabs.map(\.id), [existing.id])
        let restored = workspaceApplication.makeWindow()
        defer { restored.windowClosed() }
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self,
            from: JSONEncoder().encode(manager.makeWindowSnapshot().snapshot))
        XCTAssertTrue(restored.restore(from: snapshot, histories: [:]))
        let restoredPlugin = try XCTUnwrap(restored.windowTabs.builtinTab(.plugins))
        XCTAssertNotEqual(restoredPlugin.id, existing.id)
        XCTAssertEqual(restored.windowTabs.dock.workEntries.map(\.id), [.tab(restoredPlugin.id)])
        XCTAssertEqual(restored.windowTabs.dock.group(containing: .tab(restoredPlugin.id))?.id,
                       manager.windowTabs.dock.group(containing: .tab(existing.id))?.id)
    }

    func testWindowTabsKeepTheirInstancesAndDockPlacementWhileProjectsChange() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let original = try XCTUnwrap(manager.activeTabWorkspace.dock.root.groups.first(where: \.isVacant))
        manager.newBrowserTab(inGroup: original.id)
        let browser = try XCTUnwrap(manager.windowTabs.selectedTab)
        manager.newSession(inGroup: original.id)
        let terminal = try XCTUnwrap(manager.windowTabs.selectedTab)
        XCTAssertTrue(manager.windowTabs.movePanels(.tab(terminal.id), into: original.id, edge: .bottom))
        let split = try XCTUnwrap(manager.windowTabs.dock.group(containing: .tab(terminal.id)))
        XCTAssertNotEqual(split.id, original.id)
        let sharedLayout = manager.dockLayout.root

        let project = Project(customDirectory: "/fixture/dock", layout: manager.dockLayout)
        manager.projects.append(project)
        manager.selectProject(id: project.id)
        XCTAssertTrue(manager.activeTabWorkspace === project)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(manager.dockLayout.root, sharedLayout)
        manager.showWindowTabs()
        XCTAssertTrue(manager.activeTabWorkspace === manager.windowTabs)
        XCTAssertTrue(manager.windowTabs.tabs.contains { $0 === browser })
        XCTAssertTrue(manager.windowTabs.selectedTab === terminal)
        XCTAssertEqual(manager.windowTabs.dock.group(containing: .tab(terminal.id))?.id, split.id)
        manager.selectProject(id: project.id)
        manager.close(project)
        XCTAssertNil(manager.selectedProject)
        XCTAssertTrue(manager.windowTabs.selectedTab === terminal)
        XCTAssertTrue(manager.windowTabs.tabs.contains { $0 === browser })
    }

    func testProjectSwitchCollapsesOnlyPreviousRootAndExpandsDestination() {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let projects = ["alpha", "beta", "gamma"].map {
            Project(customDirectory: "/fixture/" + $0, layout: manager.dockLayout)
        }
        let first = projects[0], second = projects[1], third = projects[2]
        manager.projects = projects
        manager.selectProject(id: first.id)
        second.filesRootExpanded = false
        third.filesRootExpanded = true
        manager.selectNextProject()
        XCTAssertEqual(manager.selectedProjectID, second.id)
        XCTAssertEqual(first.filesRootExpanded, false)
        XCTAssertEqual(second.filesRootExpanded, true)
        XCTAssertEqual(third.filesRootExpanded, true, "A manually expanded third project stays open")
        manager.selectPreviousProject()
        XCTAssertEqual(first.filesRootExpanded, true)
        XCTAssertEqual(second.filesRootExpanded, false)
        first.filesRootExpanded = false
        manager.selectProject(id: first.id)
        XCTAssertEqual(first.filesRootExpanded, false, "Selecting the same project must not reopen it")
    }

    func testProjectSwitchWithoutAutoCollapseStillExpandsDestination() {
        let settings = AppSettings.shared
        let original = settings.filesProjectCollapseScope
        defer { settings.filesProjectCollapseScope = original }
        settings.filesProjectCollapseScope = .none
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let first = Project(customDirectory: "/fixture/alpha", layout: manager.dockLayout)
        let second = Project(customDirectory: "/fixture/beta", layout: manager.dockLayout)
        manager.projects = [first, second]
        manager.selectProject(id: first.id)
        second.filesRootExpanded = false
        manager.selectProject(id: second.id)
        XCTAssertEqual(first.filesRootExpanded, true)
        XCTAssertEqual(second.filesRootExpanded, true, "Disabling collapse must not disable expansion")
        settings.filesProjectCollapseScope = .previous
        XCTAssertEqual(first.filesRootExpanded, true, "Changing the setting does not immediately alter roots")
        XCTAssertEqual(second.filesRootExpanded, true)
        manager.selectProject(id: first.id)
        XCTAssertEqual(first.filesRootExpanded, true)
        XCTAssertEqual(second.filesRootExpanded, false)
    }

    func testProjectSwitchSettingsMatchAllDisclosureCombinations() {
        let settings = AppSettings.shared
        let original = (settings.filesProjectCollapseScope,
                        settings.filesAutoExpandSelectedProject, settings.filesToggleCurrentProjectOnRepeat)
        defer {
            (settings.filesProjectCollapseScope,
             settings.filesAutoExpandSelectedProject, settings.filesToggleCurrentProjectOnRepeat) = original
        }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let projects = ["alpha", "beta", "gamma"].map {
            Project(customDirectory: "/fixture/" + $0, layout: manager.dockLayout)
        }
        let first = projects[0], second = projects[1], third = projects[2]
        manager.projects = projects
        for scope in ProjectCollapseScope.allCases {
            settings.filesProjectCollapseScope = scope
            for expand in [false, true] {
                settings.filesAutoExpandSelectedProject = expand
                for repeatToggle in [false, true] {
                    settings.filesToggleCurrentProjectOnRepeat = repeatToggle
                    for alreadyOpen in [false, true] {
                        manager.selectProject(id: first.id)
                        first.filesRootExpanded = true
                        second.filesRootExpanded = alreadyOpen
                        third.filesRootExpanded = true
                        let expectedOpen = alreadyOpen || expand
                        manager.activateProjectSelection(id: second.id)
                        XCTAssertEqual(manager.selectedProjectID, second.id)
                        XCTAssertEqual(first.filesRootExpanded, scope == .none)
                        XCTAssertEqual(second.filesRootExpanded, expectedOpen)
                        XCTAssertEqual(third.filesRootExpanded, scope != .all)
                        manager.activateProjectSelection(id: second.id)
                        XCTAssertEqual(manager.selectedProjectID, second.id)
                        XCTAssertEqual(second.filesRootExpanded, repeatToggle ? !expectedOpen : expectedOpen)
                        XCTAssertEqual(first.filesRootExpanded, scope == .none)
                        XCTAssertEqual(third.filesRootExpanded, scope != .all)
                        manager.selectProject(id: second.id)
                        XCTAssertEqual(second.filesRootExpanded, repeatToggle ? !expectedOpen : expectedOpen,
                                       "Programmatic selection must not toggle disclosure")
                        manager.activateProjectSelection(id: UUID())
                        XCTAssertEqual(manager.selectedProjectID, second.id)
                        XCTAssertEqual(second.filesRootExpanded, repeatToggle ? !expectedOpen : expectedOpen)
                    }
                }
            }
        }
    }

    func testAutoCollapsePreservesRootsAcrossSpacesAndAppliesInUngroupedList() throws {
        let settings = AppSettings.shared
        let original = settings.spacesEnabled
        defer { settings.spacesEnabled = original }
        settings.spacesEnabled = true
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let first = Project(customDirectory: "/fixture/alpha", layout: manager.dockLayout)
        let second = Project(customDirectory: "/fixture/beta", layout: manager.dockLayout)
        let third = Project(customDirectory: "/fixture/gamma", layout: manager.dockLayout)
        manager.projects = [first, second, third]
        manager.selectProject(id: first.id)
        let initial = manager.selectedSpaceID
        let target = try XCTUnwrap(manager.addSpaceForSettings())
        manager.updateSpace(target.space, name: "Research")
        manager.moveProject(second.id, toSpace: target.space)
        second.filesRootExpanded = false
        manager.selectSpace(target.space)
        XCTAssertEqual(first.filesRootExpanded, true)
        XCTAssertEqual(second.filesRootExpanded, false)
        manager.selectSpace(initial)
        XCTAssertEqual(first.filesRootExpanded, true)
        XCTAssertEqual(second.filesRootExpanded, false)
        manager.selectProject(id: third.id)
        XCTAssertEqual(first.filesRootExpanded, false)
        XCTAssertEqual(third.filesRootExpanded, true)
        settings.spacesEnabled = false
        manager.selectProject(id: second.id)
        XCTAssertEqual(third.filesRootExpanded, false)
        XCTAssertEqual(second.filesRootExpanded, true)
    }

    func testProjectSwitchOnlyInvalidatesFileHistoryWhenPresented() {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let first = Project(customDirectory: "/fixture/alpha", layout: manager.dockLayout)
        let second = Project(customDirectory: "/fixture/beta", layout: manager.dockLayout)
        manager.projects = [first, second]
        manager.selectProject(id: first.id)

        let updates = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking({ _ = manager.fileHistoryRequest }) {
            updates.withLock { $0 += 1 }
        }
        manager.selectProject(id: second.id)
        XCTAssertEqual(updates.withLock { $0 }, 0, "A closed popover must not invalidate every anchor")

        let path = "/fixture/beta/readme.md"
        let target = second.panelContext
        manager.fileHistoryRequest = FileHistoryRequest(path: path, context: target,
            connectionRevision: target.connectionRevision, anchor: .fileRow(path))
        XCTAssertEqual(updates.withLock { $0 }, 1)
        manager.selectProject(id: first.id)
        XCTAssertNil(manager.fileHistoryRequest, "The previous project's popup must not survive the switch")
    }

    func testFileMenuUsesTheFocusedDocumentAcrossItsSourceAndCompanion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("SECURITY.md")
        try "# Security\n\nBody.\n".write(to: path, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(path.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected Markdown") }
        try await file.waitForText()
        let window = FileMenuTestWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)
        window.permitsKey = true
        XCTAssertNotNil(manager.filePreviewMenuTitle)
        XCTAssertTrue(manager.focusedFileMenuTab === tab)
        project.showFilePreviewSideBySide(for: tab)
        project.dock.select(.filePreview(tab.id))
        XCTAssertTrue(project.focusedTab === tab)
        XCTAssertNotNil(manager.filePreviewMenuTitle,
                        "The File menu already accepts the companion's underlying document")
        XCTAssertTrue(manager.focusedFileMenuTab === tab,
                      "Right-clicking the same document must not disagree merely because its preview owns input")
        project.dock.selectForContextMenu(.tab(tab.id))
        XCTAssertNil(manager.filePreviewMenuTitle, "A popup owns its native shortcut until dismissal")
        XCTAssertTrue(manager.focusedFileMenuTab === tab)
        project.dock.clearContextTarget()
        project.dock.select(.files)
        XCTAssertNil(manager.focusedFileMenuTab, "The tab context menu still follows the active document")
        XCTAssertEqual(manager.filePreviewMenuTitle, FilePreviewMode.source.title,
                       "The File menu should resolve the current project's recent Markdown from Files")
        manager.toggleFilePreview()
        XCTAssertEqual(project.filePreviewMode(for: tab), .source)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files, "Toggling a document must not activate it")
        XCTAssertEqual(try Data(contentsOf: path), Data("# Security\n\nBody.\n".utf8))
        project.selectTab(tab.id)
        window.permitsKey = false
        XCTAssertNil(manager.focusedFileMenuTab)
        XCTAssertNil(manager.filePreviewMenuTitle)
        window.permitsKey = true
        manager.toggleCommandPalette()
        XCTAssertNil(manager.focusedFileMenuTab)
        XCTAssertNil(manager.filePreviewMenuTitle)
        manager.dismissCommandPalette(restoringFocus: false)
        manager.chooseSSHItems()
        XCTAssertNil(manager.focusedFileMenuTab)
        XCTAssertNil(manager.filePreviewMenuTitle)
        manager.dismissSSHFolderPicker()
        let other = Project(customDirectory: root.path + "/other", layout: manager.dockLayout)
        manager.projects.append(other)
        manager.selectedProjectID = other.id
        XCTAssertNil(manager.focusedFileMenuTab)
        manager.selectedProjectID = project.id
        project.newBrowserTab(initialFocus: .none)
        XCTAssertNotNil(project.focusedTab)
        XCTAssertNil(manager.focusedFileMenuTab)
        XCTAssertNil(manager.filePreviewMenuTitle)
    }

    func testRecentFilePreviewMenuKeepsRealFilesAndWorkspaceScopes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let window = FileMenuTestWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)
        window.permitsKey = true
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)

        let fixtures = [
            ("article.md", "# Paper\n", FilePreviewKind.markdown),
            ("article.mdx", "# Note\n", .markdown),
            ("table.csv", "name,value\nA,1\n", .delimited),
            ("table.tsv", "name\tvalue\nA\t1\n", .delimited),
            ("figure.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>\n", .svg),
            ("browser.htm", "<p>Page</p>\n", .html),
        ]
        var opened: [PaneTab] = []
        for (index, (name, source, kind)) in fixtures.enumerated() {
            let url = root.appendingPathComponent(name)
            try Data(source.utf8).write(to: url)
            manager.openFile(url.path)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else { return XCTFail("Expected a local file") }
            try await file.waitForText()
            opened.append(tab)
            let tool: DockItem = index.isMultiple(of: 2) ? .files : .git
            project.dock.select(tool)
            let starting = project.filePreviewMode(for: tab)
            let next: FilePreviewMode = starting == .source ? .preview : .source
            XCTAssertEqual(manager.filePreviewMenuTitle, next.title(for: kind), name)
            manager.toggleFilePreview()
            XCTAssertEqual(project.filePreviewMode(for: tab), next, name)
            XCTAssertEqual(project.dock.activeGroup?.selected, tool, name)
            manager.toggleFilePreview()
            XCTAssertEqual(project.filePreviewMode(for: tab), starting, name)
            XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8), name)
        }

        let markdown = try XCTUnwrap(opened.first)
        let csv = opened[2]
        project.selectTab(markdown.id)
        project.selectTab(csv.id)
        let originalCSVMode = project.filePreviewMode(for: csv)
        let plain = root.appendingPathComponent("plain.txt")
        try "Plain source".write(to: plain, atomically: true, encoding: .utf8)
        manager.openFile(plain.path)
        XCTAssertNil(manager.filePreviewMenuTitle, "An explicit ordinary document must not choose another tab")
        XCTAssertFalse(manager.canShowFilePreviewSideBySide)
        manager.toggleFilePreview()
        XCTAssertEqual(project.filePreviewMode(for: csv), originalCSVMode)

        project.dock.select(.files)
        let filesGroup = project.dock.activeGroupID
        XCTAssertTrue(manager.canShowFilePreviewSideBySide)
        manager.showFilePreviewSideBySide()
        XCTAssertEqual(project.filePreviewMode(for: csv), .sideBySide, "Use the chosen recent CSV for the alternate")
        XCTAssertFalse(manager.canShowFilePreviewSideBySide)
        XCTAssertEqual(project.dock.activeGroupID, filesGroup)
        manager.toggleFilePreview()
        XCTAssertEqual(project.filePreviewMode(for: csv), .source)
        XCTAssertEqual(project.dock.activeGroupID, filesGroup)
        manager.closePanel(.tab(csv.id), in: project)
        for _ in 0..<100 where project.tabs.contains(where: { $0 === csv }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(project.tabs.contains { $0 === csv })
        manager.toggleFilePreview()
        XCTAssertEqual(project.filePreviewMode(for: markdown), .preview, "A closed tab cannot remain the target")

        let normalSpace = manager.selectedSpaceID
        let emptySpace = try XCTUnwrap(manager.addSpace(named: "Empty"))
        manager.selectSpace(emptySpace)
        XCTAssertNil(manager.filePreviewMenuTitle, "An empty Space cannot use the hidden project's documents")
        manager.toggleFilePreview()
        XCTAssertEqual(project.filePreviewMode(for: markdown), .preview)
        manager.selectSpace(normalSpace)
        XCTAssertNotNil(manager.filePreviewMenuTitle)

        let other = Project(customDirectory: root.path + "/other", layout: manager.dockLayout)
        manager.projects.append(other)
        manager.selectProject(id: other.id)
        XCTAssertNil(manager.filePreviewMenuTitle, "An empty project cannot use another project's recent document")
        manager.toggleFilePreview()
        XCTAssertEqual(project.filePreviewMode(for: markdown), .preview)
    }

    func testCloseOthersKeepsBackgroundGroupSelectionWithoutActivatingIt() throws {
        let project = Project(customDirectory: "/fixture/background menu", layout: .init())
        for _ in 0..<5 { project.newBrowserTab(initialFocus: .none) }
        let tabs = project.tabs
        let destination = try XCTUnwrap(project.dock.group(containing: .files))
        XCTAssertTrue(project.movePanels(.tab(tabs[1].id), into: destination.id,
            items: Array(tabs[1...3]).map { .tab($0.id) }))
        project.selectTab(tabs[0].id)
        project.dock.select(.tab(tabs[2].id), activating: false, extending: .toggle)
        let active = project.dock.activeGroupID
        let displayed = project.dock.root.group(id: destination.id)?.selected
        project.dock.selectForContextMenu(.tab(tabs[1].id))
        project.closePanels(project.otherTabCloseTargets(keeping: .tab(tabs[1].id)))
        XCTAssertEqual(project.dock.activeGroupID, active)
        XCTAssertEqual(project.selectedTabID, tabs[0].id)
        XCTAssertEqual(project.dock.root.group(id: destination.id)?.selected, displayed)
        XCTAssertEqual(project.tabs.map(\.id), [tabs[0].id, tabs[1].id, tabs[2].id, tabs[4].id])
        XCTAssertNotNil(project.dock.group(containing: .files))
        XCTAssertNotNil(project.dock.group(containing: .git))
    }

    func testCloseOthersUsesUnselectedContextTargetAndKeepsSingletonTools() throws {
        let project = Project(customDirectory: "/fixture/alternate close menu", layout: .init())
        for _ in 0..<3 { project.newBrowserTab(initialFocus: .none) }
        let tabs = project.tabs
        let group = try XCTUnwrap(project.dock.group(containing: .tab(tabs[0].id)))
        XCTAssertTrue(project.dock.move(.git, into: group.id))
        project.selectTab(tabs[0].id)
        project.selectTab(tabs[2].id, extending: .toggle)
        project.dock.selectForContextMenu(.tab(tabs[1].id))
        project.closePanels(project.otherTabCloseTargets(keeping: .tab(tabs[1].id)))
        XCTAssertEqual(project.tabs.map(\.id), [tabs[1].id])
        XCTAssertEqual(project.dock.group(containing: .git)?.id, group.id)
        XCTAssertNotNil(project.dock.group(containing: .files))
    }

    func testMainMenuCloseOthersUsesActiveGroupAndSelectionNotContextTarget() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/main menu others", layout: manager.dockLayout)
        let otherProject = Project(customDirectory: "/fixture/other project", layout: manager.dockLayout)
        manager.projects = [project, otherProject]
        manager.selectedProjectID = project.id
        for _ in 0..<5 { project.newBrowserTab(initialFocus: .none) }
        otherProject.newBrowserTab(initialFocus: .none)
        let tabs = project.tabs
        let destination = try XCTUnwrap(project.dock.group(containing: .files))
        XCTAssertTrue(project.movePanels(.tab(tabs[3].id), into: destination.id,
            items: Array(tabs[3...4]).map { .tab($0.id) }))

        manager.showPanel(.files)
        XCTAssertFalse(manager.canCloseOtherPanels)
        manager.closeOtherPanels()
        XCTAssertEqual(project.tabs.map(\.id), tabs.map(\.id))

        project.selectTab(tabs[0].id)
        project.selectTab(tabs[1].id, extending: .toggle)
        project.dock.selectForContextMenu(.tab(tabs[3].id))
        XCTAssertTrue(manager.canCloseOtherPanels)
        manager.closeOtherPanels()
        XCTAssertEqual(project.tabs.map(\.id), [tabs[0].id, tabs[1].id, tabs[3].id, tabs[4].id])
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[1].id))
        XCTAssertFalse(manager.canCloseOtherPanels)
        XCTAssertEqual(otherProject.tabs.count, 1)
        XCTAssertNotNil(project.dock.group(containing: .files))
        XCTAssertNotNil(project.dock.group(containing: .git))

        manager.selectedProjectID = otherProject.id
        XCTAssertFalse(manager.canCloseOtherPanels)
        manager.closeOtherPanels()
        XCTAssertEqual(otherProject.tabs.count, 1)
        XCTAssertEqual(project.tabs.count, 4)
    }

    func testEverySmallGroupSelectionAndInsertionBoundaryIsAtomic() throws {
        for count in 1...6 {
            for mask in 1..<(1 << count) {
                for index in -1...(count + 1) {
                    let dock = DockWorkspaceModel(layout: .init())
                    let ids = (0..<count).map { _ in UUID() }
                    let items = ids.map(DockItem.tab)
                    dock.syncTabs(ids, near: nil)
                    let source = try XCTUnwrap(dock.group(containing: items[0]))
                    let selectedIndices = (0..<count).filter { mask & (1 << $0) != 0 }
                    let selected = selectedIndices.map { items[$0] }
                    dock.select(selected[0])
                    for item in selected.dropFirst() { dock.select(item, extending: .toggle) }
                    let before = dock.root
                    var snapshots = 0
                    dock.onSnapshotChange = { snapshots += 1 }
                    let insertion = min(max(index, 0), count)
                    let noOp = (try XCTUnwrap(selectedIndices.first)...XCTUnwrap(selectedIndices.last) + 1).contains(insertion)
                    let moved = dock.move(selected[0], into: source.id, index: index)
                    XCTAssertEqual(moved, !noOp)
                    XCTAssertEqual(snapshots, noOp ? 0 : 1)
                    if noOp { XCTAssertEqual(dock.root, before) }
                    else {
                        var expected = items.filter { !selected.contains($0) }
                        expected.insert(contentsOf: selected, at: insertion - selectedIndices.filter { $0 < insertion }.count)
                        XCTAssertEqual(dock.activeGroup?.items, expected)
                        XCTAssertEqual(dock.selection(in: source.id), selected)
                    }
                }
            }
        }
    }

    func testBatchMoveMatrixPreservesOrderUniquenessAndRejectsInvalidSources() throws {
        for count in [1, 2, 32] {
            for edge in [nil, DockEdge.left, .right, .top, .bottom] {
                for entireGroup in [false, true] {
                    let dock = DockWorkspaceModel(layout: .init())
                    let ids = (0..<count).map { _ in UUID() }
                    let items = ids.map(DockItem.tab)
                    dock.syncTabs(ids, near: nil)
                    let source = try XCTUnwrap(dock.group(containing: items[0]))
                    let target = try XCTUnwrap(dock.group(containing: .files))
                    let selected = entireGroup ? items : items.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element)
                    dock.select(selected[0])
                    for item in selected.dropFirst() { dock.select(item, extending: .toggle) }
                    let before = dock.root
                    var snapshots = 0
                    dock.onSnapshotChange = { snapshots += 1 }
                    for invalid in [[], [items[0], items[0]], [items[0], .git], [.tab(UUID())]] as [[DockItem]] {
                        XCTAssertFalse(dock.move(items[0], into: target.id, edge: edge, items: invalid))
                        XCTAssertEqual(dock.root, before)
                    }
                    XCTAssertFalse(dock.move(items[0], into: target.id, items: selected, sourceGroupID: UUID()))
                    XCTAssertFalse(dock.move(items[0], into: UUID(), items: selected))
                    XCTAssertEqual(snapshots, 0)
                    XCTAssertTrue(dock.move(selected[0], into: target.id, edge: edge, items: selected.reversed(), sourceGroupID: source.id))
                    let movedGroup = try XCTUnwrap(dock.group(containing: selected[0]))
                    XCTAssertEqual(movedGroup.items.filter { selected.contains($0) }, selected)
                    XCTAssertEqual(dock.selection(in: movedGroup.id), selected)
                    XCTAssertEqual(dock.root.group(id: source.id)?.items ?? [], items.filter { !selected.contains($0) })
                    XCTAssertEqual(dock.root.groups.flatMap(\.items).count, count + 2)
                    XCTAssertEqual(Set(dock.root.groups.flatMap(\.items)).count, count + 2)
                    XCTAssertEqual(snapshots, 1)
                }
            }
        }
    }

    func testIdleDragCancellationDoesNotInvalidateDockObservation() async throws {
        let project = Project(customDirectory: "/fixture/idle drag", layout: .init())
        let dragging = DockTabDragCoordinator()
        let invalidation = expectation(description: "No preview mutation without a drag position")
        invalidation.isInverted = true
        withObservationTracking({ _ = dragging.position }) { invalidation.fulfill() }
        for _ in 0..<30 { dragging.cancel() }
        dragging.begin(.files, dock: project.dock)
        dragging.cancel()
        await fulfillment(of: [invalidation], timeout: 0.1)
        XCTAssertNil(dragging.position)
    }

    func testDragSourceCannotRestartAfterCancelResizeOrLayoutInvalidation() throws {
        let project = Project(customDirectory: "/fixture/drag", layout: .init())
        project.newBrowserTab(initialFocus: .none)
        project.newBrowserTab(initialFocus: .none)
        let dock = project.dock
        let items = project.tabs.map { DockItem.tab($0.id) }
        project.selectTab(project.tabs[0].id)
        project.selectTab(project.tabs[1].id, extending: .toggle)
        let target = try XCTUnwrap(dock.group(containing: .files))
        let bounds = CGRect(x: 100, y: 100, width: 1000, height: 600)
        let frame = try XCTUnwrap(DockLayout(dock.root, in: bounds).panes.first { $0.id == target.id }).frame
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let dragging = DockTabDragCoordinator()
        let before = dock.root
        for invalidation in 0..<3 {
            dragging.setRootFrame(bounds)
            dragging.begin(items[0], dock: dock)
            dragging.update(items[0], at: point, dock: dock)
            XCTAssertEqual(dragging.position?.items, items)
            switch invalidation {
            case 0: dragging.cancel()
            case 1: dragging.setRootFrame(bounds.offsetBy(dx: 1, dy: 0))
            default:
                let other = Project(customDirectory: "/fixture/other window", layout: .init())
                dragging.finish(project: other)
                XCTAssertEqual(other.tabs.count, 0)
            }
            dragging.update(items[0], at: point, dock: dock)
            dragging.finish(project: project)
            XCTAssertEqual(dock.root, before)
            XCTAssertNil(dragging.position)
        }
        dragging.setRootFrame(bounds)
        dragging.begin(items[0], dock: dock)
        dragging.update(items[0], at: point, dock: dock)
        dock.closeLayoutItems([.git])
        let changed = dock.root
        dragging.update(items[0], at: point, dock: dock)
        dragging.finish(project: project)
        XCTAssertEqual(dock.root, changed)
        XCTAssertTrue(project.tabs.enumerated().allSatisfy { items[$0.offset] == .tab($0.element.id) })
    }

    func testBatchMoveCollapsesOnlyItsSourceAndPublishesOneFinalLayout() throws {
        for edge in [nil, DockEdge.left, .right, .top, .bottom] {
            let layout = DockWindowLayout()
            let source = DockGroup(items: [.files, .git])
            let target = DockGroup(items: [])
            let empty = DockGroup(items: [])
            layout.root = .split(DockSplit(axis: .horizontal, fraction: 0.5,
                first: .group(source), second: .split(DockSplit(axis: .vertical, fraction: 0.5,
                    first: .group(target), second: .group(empty)))))
            let dock = DockWorkspaceModel(layout: layout)
            dock.select(.files)
            dock.select(.git, extending: .toggle)
            var snapshots: [DockNode] = []
            var deactivated: [DockItem] = []
            dock.onSnapshotChange = { snapshots.append(dock.root) }
            dock.onDeactivate = { deactivated.append($0) }
            XCTAssertTrue(dock.move(.git, into: target.id, edge: edge))
            XCTAssertNil(dock.root.group(id: source.id))
            XCTAssertNotNil(dock.root.group(id: empty.id), "Unrelated empty drop targets must survive")
            XCTAssertEqual(dock.selection(in: try XCTUnwrap(dock.activeGroupID)), [.files, .git])
            XCTAssertEqual(dock.activeGroup?.selected, .git)
            XCTAssertEqual(snapshots, [dock.root])
            XCTAssertTrue(deactivated.isEmpty, "Moving active content never deactivates it through an intermediate layout")
            let items = dock.root.groups.flatMap(\.items)
            XCTAssertEqual(Set(items.filter { !$0.isWorkspaceBlank }), [.files, .git])
            XCTAssertEqual(dock.root.group(id: empty.id)?.items, [.workspaceBlank(empty.id)])
        }
    }

    func testBatchReorderRejectsSelectionInteriorAndAdjustsAllRemovedIndices() throws {
        for index in [-2, 0, 1, 2, 3, 4, 5, 6, 99] {
            let dock = DockWorkspaceModel(layout: .init())
            let ids = (0..<6).map { _ in UUID() }
            let items = ids.map(DockItem.tab)
            dock.syncTabs(ids, near: nil)
            let group = try XCTUnwrap(dock.group(containing: items[0]))
            dock.select(items[1])
            dock.select(items[3], extending: .toggle)
            let before = dock.root
            var snapshots = 0
            dock.onSnapshotChange = { snapshots += 1 }
            let moved = dock.move(items[1], into: group.id, index: index)
            if (1...4).contains(index) {
                XCTAssertFalse(moved, "A drop within the selected span is a no-op: \(index)")
                XCTAssertEqual(dock.root, before)
                XCTAssertEqual(snapshots, 0)
                XCTAssertEqual(dock.activeGroup?.selected, items[3])
            } else {
                let originalIndex = min(max(index, 0), items.count)
                let adjusted = originalIndex - [1, 3].filter { $0 < originalIndex }.count
                var expected = [items[0], items[2], items[4], items[5]]
                expected.insert(contentsOf: [items[1], items[3]], at: adjusted)
                XCTAssertTrue(moved)
                XCTAssertEqual(dock.root.group(id: group.id)?.items, expected)
                XCTAssertEqual(dock.activeGroup?.selected, items[1])
                XCTAssertEqual(snapshots, 1)
            }
        }
    }

    func testTabSelectionKeepsIslandsAndRemovesOnlyOppositeAnchorSide() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let items = (0..<5).map { _ in DockItem.tab(UUID()) }
        dock.syncTabs(items.compactMap { if case .tab(let id) = $0 { id } else { nil } }, near: nil)
        let group = try XCTUnwrap(dock.group(containing: items[0]))
        dock.select(items[0])
        dock.select(items[2], extending: .toggle)
        dock.select(items[4], extending: .range)
        XCTAssertEqual(dock.selection(in: group.id), [items[0], items[2], items[3], items[4]])
        dock.select(items[3], extending: .range)
        XCTAssertEqual(dock.selection(in: group.id), [items[0], items[2], items[3], items[4]])
        dock.select(items[2], extending: .range)
        XCTAssertEqual(dock.selection(in: group.id), [items[0], items[2]])
        dock.select(items[4], extending: .range)
        dock.select(items[1], extending: .range)
        XCTAssertEqual(dock.selection(in: group.id), Array(items[0...2]))
        XCTAssertEqual(dock.activeGroup?.selected, items[1])
        dock.select(items[1], extending: .toggle, preferred: [items[2], items[0]])
        XCTAssertEqual(dock.activeGroup?.selected, items[2])
        XCTAssertEqual(dock.selection(in: group.id), [items[0], items[2]])
        dock.select(items[0], extending: .toggle)
        dock.select(items[2], extending: .toggle)
        XCTAssertEqual(dock.selection(in: group.id), [items[2]])
    }

    func testDockDragUsesTheExistingSelectionAndOrdinaryClickClearsIt() throws {
        let layout = DockWindowLayout()
        let toolGroup = DockGroup(items: [.files, .git])
        layout.root = .split(DockSplit(axis: .horizontal, fraction: 0.5,
            first: .group(DockGroup(items: [])), second: .group(toolGroup)))
        let dock = DockWorkspaceModel(layout: layout)
        let group = try XCTUnwrap(dock.group(containing: .files))
        dock.select(.files)
        dock.select(.git, extending: .toggle)
        var snapshots = 0
        dock.onSnapshotChange = { snapshots += 1 }
        XCTAssertEqual(dock.selection(in: group.id), [.files, .git])
        XCTAssertEqual(dock.commandTargets(for: .git), [.files, .git])
        dock.selectForContextMenu(.files)
        XCTAssertEqual(dock.commandTargets(for: .files), [.files, .git])
        dock.select(.git)
        XCTAssertEqual(dock.selection(in: group.id), [.git])
        XCTAssertEqual(snapshots, 0, "Transient selection must not be persisted")
        dock.select(.files, extending: .toggle)
        dock.activate(try XCTUnwrap(dock.root.groups.first { $0.isVacant }).id)
        XCTAssertEqual(dock.selection(in: group.id), [.files])
        XCTAssertNil(dock.anchor(in: group.id))
    }

    func testSelectionPrunesRemovedMembersAndAnchorAndDoesNotCrossWindows() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let ids = (0..<32).map { _ in UUID() }
        dock.syncTabs(ids, near: nil)
        dock.select(.tab(ids[0]))
        dock.select(.tab(ids[31]), extending: .range)
        let group = try XCTUnwrap(dock.activeGroup)
        XCTAssertEqual(dock.selection(in: group.id).count, 32)
        dock.syncTabs(Array(ids.dropFirst()), near: nil)
        XCTAssertNil(dock.anchor(in: group.id))
        XCTAssertEqual(dock.selection(in: group.id).count, 31)
        XCTAssertTrue(DockWorkspaceModel(layout: .init()).selection(in: group.id).isEmpty)
        dock.select(.tab(ids[1]), extending: .range)
        XCTAssertTrue(dock.selection(in: group.id).contains(try XCTUnwrap(dock.activeGroup?.selected)))
        dock.syncTabs([], near: nil)
        XCTAssertEqual(dock.selection(in: group.id), [.workspaceBlank(group.id)])
        XCTAssertNil(dock.anchor(in: group.id))
    }

    func testGitChangesPreviewDisplaysDiffWithoutActivatingEditorGroup() throws {
        let project = Project(customDirectory: "/fixture/Git preview", layout: .init())
        let gitGroup = try XCTUnwrap(project.dock.group(containing: .git))
        project.dock.select(.git)
        let repo = "/tmp/bailey-focus-git-preview"
        project.openDiff(repoRoot: repo, path: "src/alpha.swift", staged: false,
                         untracked: true, origPath: nil, activating: false)
        let diff = try XCTUnwrap(project.selectedTab)
        let destination = try XCTUnwrap(project.dock.group(containing: .tab(diff.id)))
        XCTAssertEqual(project.dock.activeGroupID, gitGroup.id)
        XCTAssertEqual(destination.selected, .tab(diff.id))
        XCTAssertNil(project.focusedContent)
        project.openDiff(repoRoot: repo, path: "src/alpha.swift", staged: false,
                         untracked: true, origPath: nil, activating: false)
        XCTAssertEqual(project.tabs.count, 1, "Preview reuses the existing Diff tab")
        XCTAssertEqual(project.dock.activeGroupID, gitGroup.id)
        project.openDiff(repoRoot: repo, path: "src/alpha.swift", staged: false,
                         untracked: true, origPath: nil, activating: true)
        XCTAssertEqual(project.dock.activeGroupID, destination.id)
        XCTAssertEqual(project.focusedContent?.id, diff.content.id)
    }

    func testGitAndFilesShareOneSlotWithoutMixingRevisionOrRepositoryIdentity() throws {
        let repo = "/fixture/source"
        let project = Project(customDirectory: repo, layout: .init())
        defer { project.terminateAll() }
        let gitGroup = try XCTUnwrap(project.dock.group(containing: .git))
        project.openFile(repo + "/same.txt")
        let keptFile = try XCTUnwrap(project.selectedTab)
        project.dock.select(.git)

        project.openDiff(repoRoot: repo, path: "same.txt", staged: false, untracked: false,
                         origPath: nil, activating: false, intent: .browse)
        let original = try XCTUnwrap(project.selectedTab)
        guard case .diff(let worktree) = original.content else { return XCTFail("Expected working diff") }
        let pane = try XCTUnwrap(project.dock.group(containing: .tab(original.id)))
        XCTAssertEqual(pane.browsingTabID, original.id)
        XCTAssertEqual(worktree.source, .worktree)
        XCTAssertEqual(project.dock.activeGroupID, gitGroup.id)

        project.openDiff(repoRoot: repo, path: "same.txt", staged: true, untracked: false,
                         origPath: nil, activating: false, intent: .browse)
        let staged = try XCTUnwrap(project.selectedTab)
        guard case .diff(let index) = staged.content else { return XCTFail("Expected staged diff") }
        XCTAssertFalse(staged === original)
        XCTAssertEqual(index.source, .staged)
        XCTAssertTrue(worktree.isRetired)
        let revision = DiffTab.Source.commit(hash: "new", parent: "base", status: "R")
        project.openHistoricalDiff(repoRoot: repo, path: "same.txt", source: revision,
                                   origPath: "before.txt", activating: false, intent: .browse)
        let history = try XCTUnwrap(project.selectedTab)
        guard case .diff(let historical) = history.content else { return XCTFail("Expected history") }
        XCTAssertEqual(historical.source, revision)
        XCTAssertEqual(historical.origPath, "before.txt")
        XCTAssertTrue(index.isRetired)
        project.browseFile(repo + "/same.txt")
        XCTAssertTrue(project.selectedTab === keptFile)
        XCTAssertEqual(project.dock.root.group(id: pane.id)?.browsingTabID, history.id)

        project.openHistoricalDiff(repoRoot: repo, path: "same.txt", source: revision, origPath: "before.txt")
        XCTAssertTrue(project.selectedTab === history)
        XCTAssertNil(project.dock.root.group(id: pane.id)?.browsingTabID)
        let linked = "/fixture/linked"
        project.openDiff(repoRoot: linked, path: "same.txt", staged: false, untracked: false,
                         origPath: nil, activating: false, intent: .browse)
        let other = try XCTUnwrap(project.selectedTab)
        guard case .diff(let linkedDiff) = other.content else { return XCTFail("Expected linked diff") }
        XCTAssertEqual(linkedDiff.repoRoot, linked)
        project.browseFile(repo + "/next.txt")
        XCTAssertTrue(linkedDiff.isRetired)
        XCTAssertTrue(project.tabs.contains { $0 === history })
        XCTAssertTrue(project.tabs.contains { $0 === keptFile })
        XCTAssertEqual(project.tabs.count, 3)
    }

    func testRestoredDiffSlotProtectsQueuedEditsAndRetiresOnlyCleanTabs() throws {
        let repo = "/fixture/restored"
        let layout = DockWindowLayout()
        let project = Project(customDirectory: repo, layout: layout)
        defer { project.terminateAll() }
        project.openDiff(repoRoot: repo, path: "editing.txt", staged: false, untracked: false,
                         origPath: nil, activating: false, intent: .browse)
        let original = try XCTUnwrap(project.selectedTab)
        let pane = try XCTUnwrap(project.dock.group(containing: .tab(original.id)))
        let saved = project.dock.snapshot(tabIDs: [original.id])
        let restored = Project(customDirectory: repo, layout: layout)
        defer { restored.terminateAll() }
        let restoredTabs = restored.restoreTabs(from: [
            .init(content: .diff(repoRoot: repo, path: "editing.txt", source: .worktree,
                                 untracked: false, origPath: nil), localFile: true)
        ])
        let restoredTab = try XCTUnwrap(restoredTabs.first)
        restored.selectTab(restoredTab.id, activating: false)
        restored.restoreDock(try JSONDecoder().decode([DockSavedGroup].self, from: JSONEncoder().encode(saved)))
        XCTAssertEqual(restored.dock.root.group(id: pane.id)?.browsingTabID, restoredTab.id)
        guard case .diff(let diff) = restoredTab.content else { return XCTFail("Expected restored working diff") }
        diff.setHasQueuedNativeEdit(true)
        restored.browseFile(repo + "/next.txt")
        XCTAssertFalse(diff.isRetired, "Browsing must not discard queued native text input")
        XCTAssertTrue(restored.tabs.contains { $0 === restoredTab })
        let new = try XCTUnwrap(restored.selectedTab)
        XCTAssertEqual(restored.dock.root.group(id: pane.id)?.browsingTabID, new.id)
        diff.setHasQueuedNativeEdit(false)
        restored.openDiff(repoRoot: repo, path: "another.txt", staged: true, untracked: false,
                          origPath: nil, activating: false, intent: .browse)
        XCTAssertFalse(restored.tabs.contains { $0 === new })
        XCTAssertTrue(restored.tabs.contains { $0 === restoredTab })
    }

    func testBrowsingFilesShowsNewAndExistingDocumentsWithoutActivatingEditor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("preview.swift").path
        try "let preview = 1\n".write(toFile: path, atomically: true, encoding: .utf8)
        let project = Project(customDirectory: directory.path, layout: .init())
        let files = try XCTUnwrap(project.dock.group(containing: .files))
        project.dock.activate(files.id)
        project.openFile(path, activating: false)
        let tab = try XCTUnwrap(project.selectedTab)
        let fileGroup = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        XCTAssertNotEqual(fileGroup.id, files.id)
        XCTAssertEqual(fileGroup.selected, .tab(tab.id))
        XCTAssertEqual(project.dock.activeGroupID, files.id)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
        XCTAssertNil(project.focusedContent)
        project.openFile(path, activating: false)
        XCTAssertEqual(project.tabs.count, 1)
        XCTAssertEqual(project.dock.activeGroupID, files.id)
        project.openFile(path)
        XCTAssertEqual(project.dock.activeGroupID, fileGroup.id)
        XCTAssertEqual(project.focusedContent?.id, tab.content.id)
    }

    func testBrowsingOnlyReplacesCleanSlotAndKeepsOtherTabsAndIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func file(_ name: String) throws -> String {
            let path = root.appendingPathComponent(name).path
            try name.write(toFile: path, atomically: true, encoding: .utf8)
            return path
        }
        let kept = try file("kept.txt"), first = try file("first.txt"), second = try file("second.txt")
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(kept)
        let keptTab = try XCTUnwrap(project.selectedTab)
        project.dock.select(.files)
        let files = try XCTUnwrap(project.dock.activeGroup)
        project.browseFile(first)
        let old = try XCTUnwrap(project.selectedTab)
        guard case .file(let oldFile) = old.content else { return XCTFail("Expected a file") }
        try await oldFile.waitForText()
        let retiredStorage = oldFile.nativeTextStorage
        let owner = try XCTUnwrap(project.dock.group(containing: .tab(old.id)))
        XCTAssertEqual(owner.browsingTabID, old.id)
        XCTAssertEqual(owner.items, [.tab(keptTab.id), .tab(old.id)])
        project.browseFile(kept)
        XCTAssertTrue(project.selectedTab === keptTab)
        XCTAssertEqual(project.dock.root.group(id: owner.id)?.browsingTabID, old.id,
                       "Browsing an existing tab does not evict the preview")
        project.browseFile(second)
        let next = try XCTUnwrap(project.selectedTab)
        XCTAssertNotEqual(next.content.id, old.content.id)
        XCTAssertEqual(oldFile.path, first, "Never retarget a live FileTab to another URL")
        XCTAssertNil(oldFile.nativeDocument, "The old clean native document is retired")
        XCTAssertEqual(retiredStorage.length, 0)
        let visible = try XCTUnwrap(project.dock.root.group(id: owner.id))
        XCTAssertEqual(visible.items, [.tab(keptTab.id), .tab(next.id)])
        XCTAssertEqual(visible.browsingTabID, next.id)
        XCTAssertEqual(project.dock.activeGroupID, files.id)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
        XCTAssertEqual(project.tabsByRecency.map(\.id), [next.id, keptTab.id])
        project.openFile(second)
        XCTAssertTrue(project.selectedTab === next)
        XCTAssertNil(project.dock.root.group(id: owner.id)?.browsingTabID)
    }

    func testFirstDocumentEditKeepsBrowsingTabEvenWhenBytesBecomeCleanAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("editing.md")
        let second = root.appendingPathComponent("other.csv")
        try "# Original\n".write(to: first, atomically: true, encoding: .utf8)
        try "Name,Value\nItem,old\n".write(to: second, atomically: true, encoding: .utf8)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.browseFile(first.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected a file") }
        try await file.waitForText()
        XCTAssertEqual(project.filePreviewMode(for: tab), .source)
        project.setFilePreviewMode(.preview, for: tab)
        XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.browsingTabID, tab.id)
        project.setFilePreviewMode(.source, for: tab)
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 2, length: 8), with: "Modified")
        XCTAssertTrue(file.isDirty)
        XCTAssertNil(project.dock.group(containing: .tab(tab.id))?.browsingTabID)
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 2, length: 8), with: "Original")
        await Task.yield()
        file.refreshDirtyState()
        XCTAssertFalse(file.isDirty)
        project.browseFile(second.path)
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "# Original\n")
        let csvTab = try XCTUnwrap(project.selectedTab)
        XCTAssertEqual(project.filePreviewMode(for: csvTab), .preview)
        XCTAssertEqual(project.dock.group(containing: .tab(csvTab.id))?.browsingTabID, csvTab.id)
    }

    func testBrowsingSlotsArePerPaneAndMoveAndRestorationDoNotReuseWrongFile() throws {
        let left = DockGroup(items: [])
        let right = DockGroup(items: [.files])
        let layout = DockWindowLayout()
        layout.root = .split(DockSplit(axis: .horizontal, fraction: 0.5,
                                      first: .group(left), second: .group(right)))
        let project = Project(customDirectory: "/synthetic/slots", layout: layout)
        defer { project.terminateAll() }
        project.browseFile("/synthetic/slots/left.txt")
        let leftTab = try XCTUnwrap(project.selectedTab)
        XCTAssertEqual(project.dock.root.group(id: left.id)?.browsingTabID, leftTab.id)
        project.openFile("/synthetic/slots/right-permanent.txt", inGroup: right.id)
        let rightPermanent = try XCTUnwrap(project.selectedTab)
        project.dock.select(.files)
        project.browseFile("/synthetic/slots/right.txt")
        let rightTab = try XCTUnwrap(project.selectedTab)
        XCTAssertEqual(project.dock.root.group(id: right.id)?.browsingTabID, rightTab.id)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(rightTab.id),
                       "A file displayed in the same group cannot leave a hidden Files view focused")
        project.browseFile("/synthetic/slots/left.txt")
        XCTAssertTrue(project.selectedTab === leftTab)
        XCTAssertEqual(project.dock.root.group(id: right.id)?.browsingTabID, rightTab.id)
        XCTAssertEqual(project.dock.activeGroupID, right.id, "Cross-group existing preview does not steal focus")

        let saved = project.dock.snapshot(tabIDs: [rightPermanent.id, leftTab.id, rightTab.id])
        let new = Project(customDirectory: project.customDirectory, layout: layout)
        defer { new.terminateAll() }
        let paths = ["/synthetic/slots/right-permanent.txt", "/synthetic/slots/left.txt", "/synthetic/slots/right.txt"]
        let restored = new.restoreTabs(from: paths.map {
            .init(content: .file(path: $0, editorState: nil), localFile: true)
        })
        new.restoreDock(try JSONDecoder().decode([DockSavedGroup].self, from: JSONEncoder().encode(saved)))
        XCTAssertEqual(new.dock.root.group(id: left.id)?.browsingTabID, restored[1].id)
        XCTAssertEqual(new.dock.root.group(id: right.id)?.browsingTabID, restored[2].id)
        XCTAssertTrue(new.movePanels(.tab(restored[1].id), into: right.id))
        XCTAssertEqual(new.dock.root.group(id: right.id)?.browsingTabID, restored[2].id)
        new.browseFile("/synthetic/slots/right-next.txt")
        XCTAssertTrue(new.tabs.contains { $0 === restored[1] }, "A moved browsing tab is permanent")
        XCTAssertFalse(new.tabs.contains { $0 === restored[2] })
    }

    func testDisplayedFilesTrackNonactiveSplitWithoutTreatingDiffAsAFile() throws {
        let project = Project(customDirectory: "/fixture/files", layout: .init())
        defer { project.terminateAll() }
        let first = project.customDirectory + "/first.swift"
        let second = project.customDirectory + "/second.swift"
        let next = project.customDirectory + "/next.swift"
        project.openFile(first)
        let firstTab = try XCTUnwrap(project.selectedTab)
        project.openFile(second)
        let secondTab = try XCTUnwrap(project.selectedTab)
        let content = try XCTUnwrap(project.dock.group(containing: .tab(firstTab.id)))
        XCTAssertEqual(project.displayedFilePaths, [second])
        XCTAssertTrue(project.movePanels(.tab(secondTab.id), into: content.id, edge: .bottom))
        XCTAssertEqual(project.displayedFilePaths, [first, second])
        project.dock.select(.files)
        project.browseFile(next)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
        XCTAssertEqual(project.displayedFilePaths, [first, next])
        XCTAssertTrue(project.tabs.contains { $0 === secondTab })

        project.openDiff(repoRoot: project.customDirectory, path: "next.swift", staged: true,
                         untracked: false, origPath: nil, activating: false, intent: .browse)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
        XCTAssertEqual(project.displayedFilePaths, [first], "A comparison is not the ordinary file document")
    }

    func testDisplayedFilesFollowTheOpenMembersNotTerminalFocus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.swift")
        let second = directory.appendingPathComponent("second.swift")
        try "let first = 1\n".write(to: first, atomically: true, encoding: .utf8)
        try "let second = 2\n".write(to: second, atomically: true, encoding: .utf8)
        let project = Project(customDirectory: directory.path, layout: DockWindowLayout())
        defer { project.terminateAll() }
        project.openFile(first.path)
        let firstTab = try XCTUnwrap(project.selectedTab)
        project.openFile(second.path)
        let secondTab = try XCTUnwrap(project.selectedTab)
        guard case .file(let firstFile) = firstTab.content,
              case .file(let secondFile) = secondTab.content else { return XCTFail("Expected real text documents") }
        try await firstFile.waitForText()
        try await secondFile.waitForText()
        let stored = try XCTUnwrap(firstFile.nativeDocument?.storage)
        let dock = project.dock
        let firstItem = DockItem.tab(firstTab.id)
        let secondItem = DockItem.tab(secondTab.id)
        let originalGroup = try XCTUnwrap(dock.group(containing: firstItem))
        XCTAssertTrue(project.movePanels(secondItem, into: originalGroup.id, edge: .bottom))
        XCTAssertEqual(project.displayedFilePaths, [first.path, second.path])
        XCTAssertTrue(dock.compose(.files, with: firstItem))
        let composition = try XCTUnwrap(dock.composition(containing: firstItem))
        let shell = PaneTab(content: .session(TerminalSession(launchCommand: "exec /bin/sh -i")))
        project.append(shell)
        let terminal = DockItem.tab(shell.id)
        XCTAssertTrue(dock.compose(terminal, with: composition.item))
        dock.select(terminal)
        XCTAssertEqual(dock.activeMember, terminal)
        let both = Set([first.path, second.path])
        XCTAssertEqual(project.displayedFilePaths, both, "The terminal does not hide an expanded editor")
        dock.select(secondItem)
        XCTAssertEqual(project.displayedFilePaths, both, "Both independent Dock regions are still showing text")
        XCTAssertTrue(dock.setMemberCollapsed(firstItem, in: composition.id, collapsed: true))
        XCTAssertEqual(project.displayedFilePaths, [second.path])
        XCTAssertTrue(dock.setMemberCollapsed(firstItem, in: composition.id, collapsed: false))
        XCTAssertEqual(project.displayedFilePaths, both)
        XCTAssertTrue(firstFile.nativeDocument?.storage === stored, "Layout changes must not recreate accepted text")
    }

    func testDockSwitchesRevealOnlyTheActiveFileInFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("a.swift")
        let second = directory.appendingPathComponent("b.swift")
        try "let a = 1\n".write(to: first, atomically: true, encoding: .utf8)
        try "let b = 2\n".write(to: second, atomically: true, encoding: .utf8)

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        let project = try XCTUnwrap(manager.selectedProject)
        let files = try XCTUnwrap(project.dock.group(containing: .files))
        project.dock.activate(files.id)
        let synced = await project.syncFiles(isCurrent: { manager.selectedProject === project })
        XCTAssertNotNil(synced)

        project.openFile(first.path, activating: false)
        let firstID = try XCTUnwrap(project.selectedTabID)
        project.openFile(second.path, activating: false)
        let secondID = try XCTUnwrap(project.selectedTabID)
        XCTAssertEqual(project.dock.activeGroupID, files.id)
        project.selectTab(firstID)
        for _ in 0..<100 where project.fileTree.selectedPath != first.path {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(project.fileTree.selectedPaths, [first.path])
        XCTAssertEqual(project.fileTree.selectedPath, first.path)

        project.selectTab(secondID)
        for _ in 0..<100 where project.fileTree.selectedPath != second.path {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(project.fileTree.selectedPaths, [second.path])
        XCTAssertEqual(project.fileTree.selectedPath, second.path)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(secondID))
    }

    func testShowingFilesAfterHiddenFileTabRevealsItsLastActiveDocument() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.swift")
        let second = directory.appendingPathComponent("second.swift")
        try "first\n".write(to: first, atomically: true, encoding: .utf8)
        try "second\n".write(to: second, atomically: true, encoding: .utf8)
        let manager = WorkspaceWindowModel(application: workspaceApplication)
        workspaceApplication.register(manager)
        manager.dockLayout.root = .group(DockGroup(items: [.files, .git], selected: .files))
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        defer { manager.windowClosed() }
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let synced = await project.syncFiles(isCurrent: { manager.selectedProject === project })
        XCTAssertNotNil(synced)
        project.openFile(first.path)
        project.openFile(second.path)
        let oldSelected = try XCTUnwrap(project.fileTree.items.first { $0.path == first.path })
        project.fileTree.select(oldSelected)
        XCTAssertEqual(project.fileTree.selectedPaths, [first.path])
        project.dock.select(.files)
        for _ in 0..<100 where project.fileTree.selectedPath != second.path {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(project.fileTree.selectedPaths, [second.path])
        XCTAssertEqual(project.fileTree.selectedPath, second.path)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
    }

    func testBrowsingSameGroupMustNotKeepFocusOnHiddenFilesPanel() throws {
        let layout = DockWindowLayout()
        layout.root = .group(DockGroup(items: [.files, .git], selected: .files))
        let project = Project(customDirectory: "/fixture/same group", layout: layout)
        let path = "/tmp/preview-in-same-group.swift"
        project.dock.select(.files)
        project.openFile(path, activating: false)
        let tab = try XCTUnwrap(project.selectedTab)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tab.id))
        XCTAssertEqual(project.focusedContent?.id, tab.content.id,
                       "When Files is hidden, a visible document must receive focus")
    }

    func testOrdinarySelectionDoesNotCalculateRecentTabOrder() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let ids = [UUID(), UUID(), UUID()]
        dock.syncTabs(ids, near: nil)
        let items = ids.map(DockItem.tab)
        var calls = 0
        func recency() -> [DockItem] {
            calls += 1
            return [items[1], items[0]]
        }
        dock.select(items[0], preferred: recency())
        dock.select(items[1], extending: .toggle, preferred: recency())
        dock.select(items[2], extending: .range, preferred: recency())
        XCTAssertEqual(calls, 0)
        dock.select(items[2], extending: .toggle, preferred: recency())
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(dock.activeGroup?.selected, items[1])
    }

    func testDefaultWindowGroupsAreNotStoredAsProjectOverrides() async throws {
        let layout = DockWindowLayout()
        let toolGroup = DockGroup(items: [.files, .git])
        layout.root = .split(DockSplit(axis: .horizontal, fraction: 0.5,
            first: .group(DockGroup(items: [])), second: .group(toolGroup)))
        let dock = DockWorkspaceModel(layout: layout)
        let invalidation = expectation(description: "Unchanged default groups do not invalidate content")
        invalidation.isInverted = true
        withObservationTracking({ _ = dock.root }) { invalidation.fulfill() }
        dock.syncTabs([], near: nil)
        await fulfillment(of: [invalidation], timeout: 0.1)
        XCTAssertTrue(dock.snapshot(tabIDs: []).isEmpty)

        let tools = try XCTUnwrap(layout.root.group(containing: .files))
        dock.select(.git)
        let overrides = dock.snapshot(tabIDs: [])
        XCTAssertEqual(overrides.map(\.id), [tools.id])
        XCTAssertEqual(overrides.first?.selected, .git)
        XCTAssertEqual(layout.root.group(id: tools.id)?.selected, .files)
        dock.select(.files)
        XCTAssertTrue(dock.snapshot(tabIDs: []).isEmpty)

        let id = UUID()
        dock.syncTabs([id], near: nil)
        let work = try XCTUnwrap(dock.group(containing: .tab(id)))
        XCTAssertEqual(dock.snapshot(tabIDs: [id]).map(\.id), [work.id])
        let restored = DockWorkspaceModel(layout: layout)
        restored.restore(dock.snapshot(tabIDs: [id]), tabIDs: [id])
        XCTAssertEqual(restored.root, dock.root)
        dock.syncTabs([], near: nil)
        XCTAssertTrue(dock.snapshot(tabIDs: []).isEmpty)
    }

    func testSyncTabsWithIdenticalLayoutDoesNotRequestSnapshot() throws {
        let project = Project(customDirectory: "/fixture/stable layout", layout: .init())
        let dock = project.dock
        var snapshots = 0
        project.onSnapshotChange = { snapshots += 1 }
        dock.syncTabs([], near: nil)
        dock.syncTabs([], near: nil)
        XCTAssertEqual(snapshots, 0, "An unchanged tab list must not publish a duplicate layout")
        let group = try XCTUnwrap(dock.group(containing: .files))
        dock.activate(group.id)
        dock.syncTabs([], near: nil)
        XCTAssertEqual(snapshots, 0, "Transient activity must not publish a layout")
    }

    func testFocusingAlreadyVisibleWorkTabsDoesNotRequestASnapshot() throws {
        let project = Project(customDirectory: "/fixture/transient focus", layout: .init())
        project.newBrowserTab(initialFocus: .none)
        let first = try XCTUnwrap(project.selectedTab)
        project.newBrowserTab(initialFocus: .none)
        let second = try XCTUnwrap(project.selectedTab)
        let target = try XCTUnwrap(project.dock.group(containing: .files))
        XCTAssertTrue(project.dock.move(.tab(first.id), into: target.id, edge: .bottom))
        project.selectTab(second.id)
        var snapshots = 0
        project.onSnapshotChange = { snapshots += 1 }
        for tab in [first, second, first, second] {
            project.selectTab(tab.id)
            XCTAssertEqual(project.selectedTabID, tab.id)
            XCTAssertEqual(project.focusedContent?.id, tab.content.id)
            XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.selected, .tab(tab.id))
        }
        XCTAssertEqual(snapshots, 0)
    }

    func testBrowserTabShortcutFeedbackTracksActualDockTargets() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let dock = manager.windowTabs.dock
        let settings = AppSettings.shared
        func key(_ character: String, code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
                windowNumber: 0, context: nil, characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: code
            ))
        }
        let firstPosition = try key("1", code: 18)
        let secondPosition = try key("2", code: 19)
        let next = try key("]", code: 30)
        let unrelated = try key("g", code: 5)

        XCTAssertNil(manager.tabShortcut(for: firstPosition))
        _ = try XCTUnwrap(manager.openSettings())
        let settingsTab = try XCTUnwrap(manager.windowTabs.builtinTab(.settings))
        XCTAssertNil(manager.tabShortcut(for: firstPosition))
        XCTAssertNil(manager.tabShortcut(for: secondPosition))
        XCTAssertNil(manager.tabShortcut(for: next))

        let pluginTab = try XCTUnwrap(manager.openPluginCenter())
        XCTAssertEqual(dock.workItems, [.tab(settingsTab.id), .tab(pluginTab.id)])
        XCTAssertEqual(manager.tabShortcut(for: firstPosition), settings.shortcutBinding(for: .tabPosition1))
        XCTAssertNil(manager.tabShortcut(for: secondPosition))
        XCTAssertEqual(manager.tabShortcut(for: next), settings.shortcutBinding(for: .nextTab))
        XCTAssertNil(manager.tabShortcut(for: unrelated))

        manager.windowTabs.selectAdjacentTab(backward: false)
        XCTAssertEqual(dock.activeWorkItem, .tab(settingsTab.id))
        XCTAssertNil(manager.tabShortcut(for: firstPosition))
        XCTAssertEqual(manager.tabShortcut(for: secondPosition), settings.shortcutBinding(for: .tabPosition2))
    }

    func testTabNavigationSkipsToolPanels() throws {
        let project = Project(customDirectory: "/fixture/Panels", layout: .init())
        let emptyGroup = try XCTUnwrap(project.dock.root.groups.first { $0.isVacant })
        project.dock.activate(emptyGroup.id)
        project.selectAdjacentTab(backward: false)
        project.selectAdjacentTab(backward: true)
        XCTAssertEqual(project.dock.activeGroupID, emptyGroup.id)
        XCTAssertEqual(project.dock.activeGroup?.selected, .workspaceBlank(emptyGroup.id))
        project.dock.select(.git)
        project.selectAdjacentTab(backward: false)
        project.selectAdjacentTab(backward: true)
        XCTAssertEqual(project.dock.activeGroup?.selected, .git)

        project.newBrowserTab(initialFocus: .none)
        let onlyTab = try XCTUnwrap(project.selectedTabID)
        project.dock.select(.files)
        project.selectAdjacentTab(backward: false)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(onlyTab))
        project.dock.select(.git)
        project.selectAdjacentTab(backward: true)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(onlyTab))

        project.newBrowserTab(initialFocus: .none)
        let order = project.dock.workEntries.compactMap { $0.id.tabID }
        XCTAssertEqual(order.count, 2)

        for (index, id) in order.enumerated() {
            project.selectPanel(.tab(id))
            project.selectAdjacentTab(backward: false)
            XCTAssertEqual(project.dock.activeGroup?.selected, .tab(order[(index + 1) % order.count]))
            project.selectAdjacentTab(backward: true)
            XCTAssertEqual(project.dock.activeGroup?.selected, .tab(id))
        }

        for tool in [DockItem.files, .git] {
            project.selectPanel(tool)
            XCTAssertEqual(project.dock.activeGroup?.selected, tool)
            project.selectAdjacentTab(backward: false)
            XCTAssertEqual(project.dock.activeGroup?.selected, .tab(order[0]))
            project.selectPanel(tool)
            project.selectAdjacentTab(backward: true)
            XCTAssertEqual(project.dock.activeGroup?.selected, .tab(order[1]))
        }

        project.dock.closeLayoutItems([.files])
        XCTAssertEqual(project.dock.workEntries.compactMap { $0.id.tabID }, order)
        project.selectAdjacentTab(backward: false)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(order[0]))
    }

    func testSettingsAndPluginParticipateInOrdinaryTabNavigationAndStacks() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let settings = try XCTUnwrap(manager.openSettings())
        let settingsTab = try XCTUnwrap(manager.windowTabs.builtinTab(.settings))
        let pluginTab = try XCTUnwrap(manager.openPluginCenter())
        let dock = manager.activeTabWorkspace.dock
        manager.activeTabWorkspace.selectAdjacentTab(backward: true)
        XCTAssertEqual(dock.activeMember, .tab(settingsTab.id))
        manager.activeTabWorkspace.selectAdjacentTab(backward: false)
        XCTAssertEqual(dock.activeMember, .tab(pluginTab.id))
        XCTAssertEqual(Set(dock.workEntries.flatMap(\.tabIDs)), [settingsTab.id, pluginTab.id])
        XCTAssertFalse(manager.isSettingsActive)

        let workspace = manager.activeTabWorkspace
        workspace.newBrowserTab(initialFocus: .none)
        let browser = DockItem.tab(try XCTUnwrap(workspace.selectedTabID))
        let settingsItem = DockItem.tab(settingsTab.id)
        let pluginItem = DockItem.tab(pluginTab.id)
        let items: Set<DockItem> = [settingsItem, pluginItem, browser]
        let order = dock.root.groups.flatMap(\.items).filter(items.contains)
        XCTAssertEqual(Set(order), items)
        for (index, item) in order.enumerated() {
            manager.selectPanel(item)
            manager.activeTabWorkspace.selectAdjacentTab(backward: false)
            XCTAssertEqual(dock.activeGroup?.selected, order[(index + 1) % order.count])
            manager.activeTabWorkspace.selectAdjacentTab(backward: true)
            XCTAssertEqual(dock.activeGroup?.selected, item)
        }
        XCTAssertEqual(Set(dock.workEntries.flatMap(\.tabIDs)), Set([settingsTab.id, pluginTab.id, try XCTUnwrap(browser.tabID)]))

        XCTAssertTrue(dock.compose(settingsItem, with: pluginItem))
        let stack = try XCTUnwrap(dock.composition(containing: pluginItem)).item
        manager.selectPanel(settingsItem)
        manager.activeTabWorkspace.selectAdjacentTab(backward: false)
        XCTAssertEqual(dock.activeGroup?.selected, browser)
        manager.activeTabWorkspace.selectAdjacentTab(backward: true)
        XCTAssertEqual(dock.activeGroup?.selected, stack)
        XCTAssertEqual(dock.activeMember, settingsItem)
        XCTAssertEqual(Set(dock.workEntries.map(\.id)), Set([stack, browser]))
        XCTAssertFalse(settings.canGoBack)
    }

    func testPanelAndProjectSelectionBeyondNineItems() throws {
        let project = Project(customDirectory: "/fixture/Many panels", layout: .init())
        for _ in 0..<12 {
            project.newBrowserTab(initialFocus: .none)
        }
        let ids = project.dock.workEntries.compactMap { $0.id.tabID }
        XCTAssertEqual(ids.count, 12)
        project.selectPanel(.tab(ids[11]))
        XCTAssertEqual(project.selectedTabID, ids[11])

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.projects = (0..<12).map {
            Project(customDirectory: "/fixture/Project \($0 + 1)", layout: manager.dockLayout)
        }
        XCTAssertEqual(manager.projects.count, 12)
        manager.selectProject(id: manager.projects[11].id)
        XCTAssertEqual(manager.selectedProjectID, manager.projects[11].id)
    }

    func testNewTabMenuOnlyOffersMissingToolsAcrossAllGroups() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let emptyGroup = try XCTUnwrap(dock.root.groups.first { $0.isVacant })
        XCTAssertEqual(dock.layout.availableTools, [])

        XCTAssertTrue(dock.move(.files, into: emptyGroup.id))
        let otherGroup = try XCTUnwrap(dock.group(containing: .git))
        XCTAssertEqual(dock.layout.availableTools, [],
                       "A tool moved into another group must not appear as addable")

        dock.closeLayoutItems([.files])
        XCTAssertEqual(dock.layout.availableTools, [.files])
        XCTAssertTrue(dock.place(.files, in: otherGroup.id))
        XCTAssertEqual(dock.layout.availableTools, [])

        dock.closeLayoutItems([.git, .files])
        XCTAssertEqual(dock.layout.availableTools, [.files, .git])
        XCTAssertEqual(DockWindowLayout().availableTools, [],
                       "Other windows retain their own available tool list")
    }

    func testToolsCanMoveIntoEmptyGroupsAtTheCenterAndEveryEdge() throws {
        for item in [DockItem.files, .git] {
            for edge in [nil, DockEdge.left, .right, .top, .bottom] {
                let dock = DockWorkspaceModel(layout: .init())
                let empty = try XCTUnwrap(dock.root.groups.first(where: { $0.isVacant }))
                XCTAssertTrue(dock.move(item, into: empty.id, edge: edge), "\(item), \(String(describing: edge))")
                XCTAssertEqual(dock.activeGroup?.selected, item)
                if edge == nil { XCTAssertEqual(dock.activeGroupID, empty.id) }
                XCTAssertEqual(dock.root.groups.flatMap(\.items).filter { $0 == item }.count, 1)
            }
        }
    }

    func testSingleAndTwoGroupLayoutsAndEmptyToolOnlyProject() throws {
        for count in [1, 2] {
            let application = WorkspaceApplication()
            let manager = WorkspaceWindowModel(application: application)
            application.register(manager)
            manager.dockLayout.root = count == 1
                ? .group(DockGroup(items: [.files, .git]))
                : .split(DockSplit(axis: .horizontal, fraction: 0.5,
                    first: .group(DockGroup(items: [.files])),
                    second: .group(DockGroup(items: [.git]))))
            defer { manager.windowClosed() }
            let project = Project(customDirectory: "/fixture/empty", layout: manager.dockLayout)
            manager.projects = [project]
            manager.selectedProjectID = project.id
            XCTAssertEqual(project.dock.root.groups.count, count)
            for tool in [ToolPanel.files, .git] {
                manager.showPanel(tool)
                XCTAssertNil(project.focusedContent)
                manager.closeActivePanelOrWindow()
                XCTAssertNil(project.dock.group(containing: tool.dockItem))
                XCTAssertTrue(manager.selectedProject === project)
                XCTAssertNotNil(project.dock.activeGroup)
            }
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertTrue(project.dock.root.groups.allSatisfy(\.isVacant))
            XCTAssertEqual(project.dock.root.groups.count, count)
            XCTAssertTrue(project.dock.activeMember?.isWorkspaceBlank == true)
        }
    }

    func testClosingRecentWorkDoesNotOverrideAnActiveTool() throws {
        let project = Project(customDirectory: "/fixture/close focus", layout: .init())
        project.newBrowserTab(initialFocus: .none)
        project.newBrowserTab(initialFocus: .none)
        let recent = try XCTUnwrap(project.selectedTab)
        project.dock.select(.files)
        let tools = project.dock.activeGroupID
        project.close(recent)
        XCTAssertEqual(project.tabs.count, 1)
        XCTAssertEqual(project.dock.activeGroupID, tools)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
        XCTAssertNil(project.focusedContent)
    }

    func testMovingActiveContentDoesNotDeactivateItThroughAnIntermediateGroup() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let id = UUID()
        dock.syncTabs([id], near: nil)
        dock.select(.tab(id))
        var deactivated: [DockItem] = []
        dock.onDeactivate = { deactivated.append($0) }
        for edge in [DockEdge.left, .right, .top, .bottom] {
            let target = try XCTUnwrap(dock.group(containing: .files))
            XCTAssertTrue(dock.move(.tab(id), into: target.id, edge: edge))
            XCTAssertEqual(dock.activeGroup?.selected, .tab(id))
            XCTAssertTrue(deactivated.isEmpty)
        }
        XCTAssertFalse(dock.move(.tab(id), into: UUID()))
        XCTAssertEqual(dock.activeGroup?.selected, .tab(id))
        dock.select(.files)
        XCTAssertEqual(deactivated, [.tab(id)])
    }

    func testActivityIsTransientAndDoesNotChangeOtherGroupSelections() throws {
        let project = Project(customDirectory: "/fixture/focus", layout: .init())
        let first = project.newBrowserTab(initialFocus: .none)
        let webView = first.webView
        let firstTab = try XCTUnwrap(project.selectedTab)
        project.newBrowserTab(initialFocus: .none)
        let dock = project.dock
        let tools = try XCTUnwrap(dock.group(containing: .files))
        XCTAssertTrue(dock.move(.tab(firstTab.id), into: tools.id, edge: .bottom))
        let selected = dock.root.groups.map(\.selected)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(dock.snapshot(tabIDs: project.tabs.map(\.id)))
        var snapshots = 0
        project.onSnapshotChange = { snapshots += 1 }
        for group in dock.root.groups {
            dock.activate(group.id)
            XCTAssertEqual(dock.activeGroupID, group.id)
            XCTAssertEqual(dock.root.groups.map(\.selected), selected)
        }
        let active = dock.activeGroupID
        dock.activate(UUID())
        XCTAssertEqual(dock.activeGroupID, active)
        XCTAssertEqual(snapshots, 0)
        XCTAssertEqual(try encoder.encode(dock.snapshot(tabIDs: project.tabs.map(\.id))), before)
        XCTAssertTrue(first.webView === webView)
        project.selectTab(firstTab.id)
        dock.select(.files)
        project.selectTab(firstTab.id)
        XCTAssertEqual(project.focusedContent?.id, first.id, "Reselecting MRU must reactivate its group")
    }

    func testActiveGroupSurvivesNestedMovesAndFallsBackAfterRemovalAndRestore() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let ids = (0..<8).map { _ in UUID() }
        dock.syncTabs(ids, near: nil)
        for (index, id) in ids.enumerated() {
            let target = try XCTUnwrap(dock.group(containing: .files))
            XCTAssertTrue(dock.move(.tab(id), into: target.id, edge: index.isMultiple(of: 2) ? .bottom : .right))
            XCTAssertEqual(dock.activeGroup?.selected, .tab(id))
        }
        XCTAssertGreaterThan(dock.root.groups.count, 6)
        let oldActive = dock.activeGroupID
        dock.syncTabs(Array(ids.dropLast()), near: nil)
        XCTAssertEqual(dock.activeGroupID, oldActive)
        XCTAssertTrue(dock.activeMember?.isWorkspaceBlank == true)
        for tool in [DockItem.files, .git] {
            dock.select(tool)
            dock.closeLayoutItems([tool])
            XCTAssertNotNil(dock.activeGroup)
        }
        let other = DockWorkspaceModel(layout: .init())
        dock.layout.root = other.layout.root
        dock.restore(other.snapshot(tabIDs: []), tabIDs: [])
        XCTAssertNotNil(dock.activeGroup)
        XCTAssertTrue(dock.root.groups.contains { $0.id == dock.activeGroupID })
        dock.syncTabs([], near: nil)
        let empty = try XCTUnwrap(dock.root.groups.first(where: { $0.isVacant }))
        dock.activate(empty.id)
        XCTAssertEqual(dock.activeMember, .workspaceBlank(empty.id))
    }

    func testProjectSwitchDoesNotChangeWindowLayoutOrOtherWindows() throws {
        let application = WorkspaceApplication()
        let first = application.makeWindow()
        let second = application.makeWindow()
        defer { first.windowClosed(); second.windowClosed() }
        let a = Project(customDirectory: "/fixture/A", layout: first.dockLayout)
        let b = Project(customDirectory: "/fixture/B", layout: first.dockLayout)
        let c = Project(customDirectory: "/fixture/C", layout: second.dockLayout)
        first.projects = [a, b]
        first.selectedProjectID = a.id
        second.projects = [c]
        second.selectedProjectID = c.id
        for project in [a, b, c] {
            project.newBrowserTab(initialFocus: .none)
            project.newBrowserTab(initialFocus: .none)
        }
        func layout(_ project: Project) -> DockNode {
            project.dock.root.mappingGroups { group in
                group.items.removeAll { $0.contentTabID != nil || $0.isWorkspaceBlank }
                group.selected = nil
            }
        }
        let independent = layout(c)
        XCTAssertEqual(layout(a), layout(b))
        guard case .split(let split) = a.dock.root else { return XCTFail("Expected split") }
        first.resizeDock(split.id, to: 0.32)
        let work = try XCTUnwrap(a.dock.group(containing: .tab(a.tabs[0].id)))
        XCTAssertTrue(a.movePanels(.tab(a.tabs[1].id), into: work.id, edge: .bottom))
        let lower = try XCTUnwrap(a.dock.group(containing: .tab(a.tabs[1].id)))
        XCTAssertTrue(a.dock.move(.git, into: work.id))
        let shared = layout(a)
        first.selectedProjectID = b.id
        XCTAssertEqual(layout(b), shared)
        XCTAssertEqual(layout(c), independent)
        XCTAssertEqual(Set(b.dock.workEntries.compactMap { $0.id.tabID }), Set(b.tabs.map(\.id)))
        guard b.dock.root.group(id: lower.id) != nil else { return XCTFail("Split must exist in every project in this window") }
        let retained = b.tabs[1]
        XCTAssertTrue(b.movePanels(.tab(retained.id), into: lower.id))
        b.selectTab(retained.id)
        first.selectedProjectID = a.id
        XCTAssertTrue(a.movePanels(.tab(a.tabs[1].id), into: work.id))
        let merged = layout(a)
        a.closePanels(a.tabs.map { .tab($0.id) })
        XCTAssertTrue(a.tabs.isEmpty)
        XCTAssertEqual(layout(a), merged, "Closing content must not collapse the window layout")
        first.selectedProjectID = b.id
        XCTAssertEqual(layout(b), merged)
        XCTAssertEqual(Set(b.dock.workEntries.compactMap { $0.id.tabID }), Set(b.tabs.map(\.id)))
        XCTAssertTrue(b.tabs.contains { $0 === retained })
        XCTAssertNotNil(b.dock.group(containing: .tab(retained.id)))
        XCTAssertEqual(layout(c), independent)
        first.projects.append(Project(customDirectory: "/fixture/New", layout: first.dockLayout))
        let new = try XCTUnwrap(first.projects.last)
        XCTAssertEqual(layout(new), merged)
        XCTAssertTrue(new.dock.workEntries.compactMap { $0.id.tabID }.isEmpty)
    }

    func testOpeningAndClosingContentDirectlyInAGroupPreservesTheWindow() throws {
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let a = Project(customDirectory: "/fixture/A", layout: window.dockLayout)
        let b = Project(customDirectory: "/fixture/B", layout: window.dockLayout)
        window.projects = [a, b]
        window.selectedProjectID = a.id
        let target = try XCTUnwrap(a.dock.group(containing: .files))
        let before = window.dockLayout.root
        a.newSession(inGroup: target.id)
        XCTAssertEqual(a.dock.group(containing: .tab(try XCTUnwrap(a.selectedTabID)))?.id, target.id)
        XCTAssertEqual(window.dockLayout.root, before)
        window.selectedProjectID = b.id
        b.newBrowserTab(initialFocus: .none)
        let selected = b.dock.activeGroup?.selected
        a.close(try XCTUnwrap(a.tabs.first))
        XCTAssertTrue(a.tabs.isEmpty)
        XCTAssertEqual(window.dockLayout.root, before)
        XCTAssertEqual(b.dock.activeGroup?.selected, selected)
        window.closePanel(.git, in: b)
        XCTAssertNil(a.dock.group(containing: .git))
        XCTAssertNil(b.dock.group(containing: .git))
        window.showPanel(.git)
        XCTAssertEqual(a.dock.group(containing: .git)?.id, b.dock.group(containing: .git)?.id)
    }

    func testStackedToolLayoutShowsABlankTabInTheUnoccupiedWorkGroup() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/stacked tools", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let workGroup = try XCTUnwrap(manager.dockLayout.root.groups.first { $0.isVacant })
        XCTAssertTrue(project.dock.compose(.git, with: .files))
        let group = try XCTUnwrap(project.dock.root.group(id: workGroup.id))
        let tab = try XCTUnwrap(group.selected, "A visible Dock group must not show a bare, unlabelled body")
        XCTAssertEqual(group.items, [tab])
        XCTAssertTrue(tab.isWorkspaceBlank)
        XCTAssertFalse(project.dock.hiddenGroupIDs.contains(group.id))
    }

    func testClosingLastWorkTabCreatesAClosableBlankTabInTheSameGroup() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/blank tab", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let group = try XCTUnwrap(project.dock.root.groups.first(where: { $0.isVacant }))
        project.newSession(inGroup: group.id)
        let original = try XCTUnwrap(project.selectedTabID)
        let layout = manager.dockLayout.root

        manager.closeActivePanelOrWindow()

        let replacement = DockItem.workspaceBlank(group.id)
        XCTAssertEqual(project.dock.activeMember, replacement)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(project.dock.group(containing: replacement)?.id, group.id)
        XCTAssertEqual(manager.dockLayout.root, layout)

        manager.closeActivePanelOrWindow()

        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertNil(project.dock.root.group(id: group.id))
        XCTAssertTrue(manager.selectedProject === project)
        XCTAssertTrue(manager.reopenLastClosed())
        XCTAssertEqual(project.tabs.count, 1)
        XCTAssertNotEqual(project.tabs.first?.id, original)
    }

    func testClosingBackgroundWorkAddsBlankTabWithoutTakingFocusAndRestoresItsGroup() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/blank background", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.newSession()
        let retained = try XCTUnwrap(project.selectedTabID)
        let active = try XCTUnwrap(project.dock.activeGroupID)
        let moved = project.newSession(inGroup: active)
        let victim = try XCTUnwrap(project.tabs.first { $0.content.id == moved.id })
        XCTAssertTrue(project.movePanels(.tab(victim.id), into: active, edge: .bottom))
        let background = try XCTUnwrap(project.dock.group(containing: .tab(victim.id))?.id)
        project.selectTab(retained)

        manager.closePanel(.tab(victim.id), in: project)

        XCTAssertEqual(project.dock.activeGroupID, active)
        XCTAssertEqual(project.selectedTabID, retained)
        XCTAssertEqual(project.tabs.map(\.id), [retained])
        XCTAssertEqual(project.dock.root.group(id: background)?.selected, .workspaceBlank(background))
        let snapshot = manager.makeWindowSnapshot()
        let restored = workspaceApplication.makeWindow()
        defer { restored.windowClosed() }
        XCTAssertTrue(restored.restore(from: snapshot.snapshot, histories: snapshot.histories))
        let restoredProject = try XCTUnwrap(restored.selectedProject)
        XCTAssertEqual(restoredProject.tabs.count, 1)
        XCTAssertEqual(restoredProject.dock.root.group(id: background)?.selected, .workspaceBlank(background))
    }

    func testOpeningContentReplacesOnlyTheBlankTabInItsOwnGroup() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/fill blank", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let destination = try XCTUnwrap(project.dock.root.groups.first(where: { $0.isVacant }))
        project.newSession(inGroup: destination.id)
        manager.closeActivePanelOrWindow()
        let blank = DockItem.workspaceBlank(destination.id)
        XCTAssertEqual(project.dock.activeMember, blank)
        XCTAssertTrue(project.tabs.isEmpty)

        let other = try XCTUnwrap(project.dock.group(containing: .git)?.id)
        project.newSession(inGroup: other)
        XCTAssertNotNil(project.dock.group(containing: blank))

        project.newSession(inGroup: destination.id)
        XCTAssertNil(project.dock.group(containing: blank))
        XCTAssertEqual(project.dock.root.group(id: destination.id)?.items.count, 1)
        XCTAssertTrue(manager.reopenLastClosed())
        XCTAssertTrue(project.dock.root.group(id: destination.id)?.items.allSatisfy { $0.tabID != nil } == true)
    }

    func testMovingActualContentIntoBlankGroupConsumesOnlyTheDestinationBlank() throws {
        let project = Project(customDirectory: "/fixture/move into blank", layout: .init())
        let work = try XCTUnwrap(project.dock.root.groups.first(where: { $0.isVacant }))
        project.newSession(inGroup: work.id)
        project.closePanels([.tab(try XCTUnwrap(project.selectedTabID))])
        let blank = DockItem.workspaceBlank(work.id)
        XCTAssertNotNil(project.dock.group(containing: blank))
        let git = try XCTUnwrap(project.dock.group(containing: .git))
        XCTAssertTrue(project.movePanels(.git, into: work.id))
        XCTAssertNil(project.dock.root.group(id: git.id))
        XCTAssertEqual(project.dock.root.group(id: work.id)?.items, [.git])
        XCTAssertNil(project.dock.group(containing: blank))
    }

    func testNewWorkTargetsTheActiveBlankGroupRatherThanAnotherGroupsRecentTab() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/active blank", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        manager.newBrowserTab()
        let retained = try XCTUnwrap(project.selectedTabID)
        let retainedGroup = try XCTUnwrap(project.dock.group(containing: .tab(retained)))
        let files = try XCTUnwrap(project.dock.group(containing: .files))
        XCTAssertNotEqual(retainedGroup.id, files.id)
        manager.closePanel(.files, in: project)
        let blank = DockItem.workspaceBlank(files.id)
        project.selectPanel(blank)
        XCTAssertEqual(project.dock.activeMember, blank)
        XCTAssertEqual(project.selectedTabID, retained, "Focusing a blank is not recent work")

        manager.newBrowserTab()
        let opened = try XCTUnwrap(project.selectedTabID)
        XCTAssertNotEqual(opened, retained)
        XCTAssertEqual(project.dock.group(containing: .tab(opened))?.id, files.id)
        XCTAssertEqual(project.dock.group(containing: .tab(retained))?.id, retainedGroup.id)
        XCTAssertFalse(project.dock.root.group(id: files.id)?.isVacant ?? true)
    }

    func testMergingTwoBlankGroupsKeepsOnlyTheDestinationBlank() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/merge blanks", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let source = try XCTUnwrap(project.dock.group(containing: .files))
        let destination = try XCTUnwrap(project.dock.group(containing: .git))
        manager.closePanel(.files, in: project)
        manager.closePanel(.git, in: project)
        let moved = try XCTUnwrap(project.dock.root.group(id: source.id)?.selected)
        let replaced = try XCTUnwrap(project.dock.root.group(id: destination.id)?.selected)
        XCTAssertNotEqual(moved, replaced)

        XCTAssertTrue(project.movePanels(moved, into: destination.id))

        XCTAssertNil(project.dock.root.group(id: source.id))
        XCTAssertEqual(project.dock.root.group(id: destination.id)?.items, [replaced])
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(project.dock.activeMember, replaced)
        XCTAssertFalse(manager.reopenLastClosed())
    }

    func testClosingWindowToolsUsesTheSameBlankTabRuleAsWorkContent() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/tool close", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let groupIDs = manager.dockLayout.root.groups.map(\.id)

        for tool in [DockItem.files, .git] {
            let group = try XCTUnwrap(project.dock.group(containing: tool))
            project.selectPanel(tool)
            manager.closeActivePanelOrWindow()
            XCTAssertNil(manager.dockLayout.root.group(containing: tool))
            XCTAssertTrue(groupIDs.contains(group.id))
            XCTAssertEqual(project.dock.root.group(id: group.id)?.selected, .workspaceBlank(group.id))
            XCTAssertTrue(project.tabs.isEmpty)
            manager.closeActivePanelOrWindow()
            XCTAssertNil(project.dock.root.group(id: group.id))
        }
    }

    func testClosingPureToolCompositionPreservesItsGroupAndCreatesOneBlankTab() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/tool stack close", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        XCTAssertTrue(project.dock.compose(.files, with: .git))
        let group = try XCTUnwrap(project.dock.group(containing: .git))
        let composition = try XCTUnwrap(group.outerItem(containing: .git))

        manager.closePanel(composition, in: project)

        XCTAssertNil(project.dock.group(containing: .git))
        XCTAssertNil(project.dock.group(containing: .files))
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(project.dock.root.group(id: group.id)?.items, [.workspaceBlank(group.id)])
    }

    func testClosePanelInEmptyDockGroupDoesNotCloseProject() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/empty dock", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let empty = try XCTUnwrap(project.dock.root.groups.first { $0.isVacant })
        project.dock.activate(empty.id)

        manager.closeActivePanelOrWindow()

        XCTAssertTrue(manager.selectedProject === project,
                      "An empty Dock group is not a request to delete its project")
        XCTAssertNil(project.dock.root.group(id: empty.id))
        XCTAssertNotNil(project.dock.group(containing: .files))
    }

    func testClosingTheLastBlankTabDoesNotLeaveABareGroupOrCloseTheProject() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let group = DockGroup(items: [])
        manager.dockLayout.root = .group(group)
        let project = Project(customDirectory: "/fixture/only blank", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let blank = DockItem.workspaceBlank(group.id)
        XCTAssertEqual(project.dock.activeMember, blank)
        manager.closeActivePanelOrWindow()
        XCTAssertTrue(manager.selectedProject === project)
        XCTAssertEqual(project.dock.root.groups.map(\.items), [[blank]])
        XCTAssertTrue(project.tabs.isEmpty)
    }

    func testClosingABlankSplitDoesNotDiscardAnotherProjectsWorkInThatSlot() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let empty = Project(customDirectory: "/fixture/empty", layout: manager.dockLayout)
        let neighbor = Project(customDirectory: "/fixture/neighbor", layout: manager.dockLayout)
        manager.projects = [empty, neighbor]
        manager.selectProject(id: neighbor.id)
        manager.newBrowserTab()
        let retained = try XCTUnwrap(neighbor.selectedTab)
        let group = try XCTUnwrap(neighbor.dock.group(containing: .tab(retained.id)))
        manager.selectProject(id: empty.id)
        manager.closePanel(.workspaceBlank(group.id), in: empty)
        XCTAssertNil(empty.dock.root.group(id: group.id))

        manager.selectProject(id: neighbor.id)
        XCTAssertTrue(neighbor.tabs.first === retained)
        let destination = try XCTUnwrap(neighbor.dock.group(containing: .tab(retained.id)))
        XCTAssertNotEqual(destination.id, group.id)
        XCTAssertEqual(destination.selected, .tab(retained.id))
    }

    func testExplicitPanelCloseKeepsActiveTargetAndRejectsAnotherProject() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/active", layout: manager.dockLayout)
        let other = Project(customDirectory: "/fixture/other", layout: manager.dockLayout)
        manager.projects = [project, other]
        manager.selectedProjectID = project.id
        manager.showPanel(.files)
        let activeGroupID = project.dock.activeGroupID

        manager.closePanel(.git, in: project)
        XCTAssertNil(project.dock.group(containing: .git))
        XCTAssertEqual(project.dock.activeGroupID, activeGroupID)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)
        XCTAssertNotNil(project.dock.group(containing: .files))

        manager.closePanel(.files, in: other)
        XCTAssertNotNil(other.dock.group(containing: .files),
                        "An outdated context menu cannot close another project's panel")

        manager.closeActivePanelOrWindow()
        XCTAssertNil(project.dock.group(containing: .files))
        XCTAssertTrue(manager.selectedProject === project)
    }

    func testRightClickInactiveFileTabKeepsActiveSelectionUntilExplicitClose() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-close-target-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (0..<3).map { directory.appendingPathComponent("file\($0).txt") }
        for file in files {
            try "original bytes\n".write(to: file, atomically: true, encoding: .utf8)
        }

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        let project = try XCTUnwrap(manager.selectedProject)
        for file in files { project.openFile(file.path) }
        let tabs = project.tabs
        XCTAssertEqual(tabs.count, 3)
        let active = try XCTUnwrap(project.dock.activeGroupID)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[2].id))

        project.dock.selectForContextMenu(.tab(tabs[1].id))
        XCTAssertEqual(project.dock.contextTarget, .tab(tabs[1].id))
        XCTAssertEqual(project.dock.activeGroupID, active)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[2].id))

        manager.closePanel(.tab(tabs[1].id), in: project)
        XCTAssertEqual(project.tabs.map(\.id), [tabs[0].id, tabs[2].id])
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[2].id))
        XCTAssertNil(project.dock.contextTarget)

        project.dock.selectForContextMenu(.tab(tabs[2].id))
        project.selectTab(tabs[0].id)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[0].id))
        manager.closeActivePanelOrWindow()
        XCTAssertEqual(project.tabs.map(\.id), [tabs[2].id])
        for file in files {
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original bytes\n")
        }
    }

    func testDirectTabCloseClearsMenuTargetWhenAnEarlierCloseIsStillPending() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-pending-close-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.txt")
        let second = directory.appendingPathComponent("second.txt")
        try "first bytes\n".write(to: first, atomically: true, encoding: .utf8)
        try "second bytes\n".write(to: second, atomically: true, encoding: .utf8)

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        let project = try XCTUnwrap(manager.selectedProject)
        project.openFile(first.path)
        project.openFile(second.path)
        let tabs = project.tabs
        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[1].id))

        // A right-clicked inactive tab can already be awaiting a save or a
        // native Cancel decision. A repeated Close must not leave its menu
        // target armed for a later system Cmd-W.
        tabs[0].content.suspendAutoSaveForClose(true)
        defer { tabs[0].content.suspendAutoSaveForClose(false) }
        project.dock.selectForContextMenu(.tab(tabs[0].id))
        manager.closePanel(.tab(tabs[0].id), in: project)

        XCTAssertNil(project.dock.contextTarget)
        XCTAssertEqual(project.tabs.map(\.id), tabs.map(\.id))
        XCTAssertEqual(project.dock.activeGroup?.selected, .tab(tabs[1].id))

        manager.closeActivePanelOrWindow()
        XCTAssertEqual(project.tabs.map(\.id), [tabs[0].id],
                       "A later Cmd-W must close active B, never retry the blocked A")
        XCTAssertEqual(try Data(contentsOf: first), Data("first bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second bytes\n".utf8))
    }

    func testLosingKeyWindowInvalidatesCurrentContextTarget() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/first", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let active = project.dock.activeGroup?.selected
        project.dock.selectForContextMenu(.git)
        XCTAssertEqual(project.dock.contextTarget, .git)

        manager.windowResignedKey()

        XCTAssertNil(project.dock.contextTarget)
        XCTAssertEqual(project.dock.activeGroup?.selected, active)
    }

    func testMainMenuCloseIgnoresContextOnlyTarget() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/main-menu", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        manager.showPanel(.files)
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)

        project.dock.selectForContextMenu(.git)
        manager.closeActivePanelOrWindow()
        XCTAssertNil(project.dock.group(containing: .files),
                     "The system Panel command must close the selected panel, not a context-only target")
        XCTAssertNotNil(project.dock.group(containing: .git))
    }

    func testRightClickToolTargetIsIndependentOfActiveGroupAndProject() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let first = Project(customDirectory: "/fixture/one", layout: manager.dockLayout)
        let second = Project(customDirectory: "/fixture/two", layout: manager.dockLayout)
        manager.projects = [first, second]
        manager.selectedProjectID = first.id
        first.dock.select(.files)
        let active = first.dock.activeGroupID

        first.dock.selectForContextMenu(.git)
        XCTAssertEqual(first.dock.contextTarget, .git)
        XCTAssertEqual(first.dock.activeGroupID, active)
        XCTAssertEqual(first.dock.activeGroup?.selected, .files)
        manager.closePanel(.git, in: first)
        XCTAssertNil(first.dock.group(containing: .git))
        XCTAssertNotNil(first.dock.group(containing: .files))

        first.dock.selectForContextMenu(.files)
        manager.selectedProjectID = second.id
        XCTAssertNil(first.dock.contextTarget)
        XCTAssertNil(second.dock.contextTarget)
        manager.selectedProjectID = first.id
        XCTAssertEqual(first.dock.activeGroup?.selected, .files)
    }

    func testToolsAreNotTheMostRecentWorkContentAndCloseTheirOwnPanel() throws {
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/focus", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let browser = project.newBrowserTab(initialFocus: .none)
        let workID = try XCTUnwrap(project.selectedTabID)
        for tool in [ToolPanel.files, .git] {
            project.selectTab(workID)
            manager.showPanel(tool)
            XCTAssertNil(project.focusedContent)
            XCTAssertEqual(project.selectedTabID, workID)
            XCTAssertFalse(manager.hasSelectedBrowser)
            XCTAssertFalse(manager.canFind)
            XCTAssertFalse(manager.canClearActiveTerminal)
            XCTAssertFalse(manager.canSaveSelectedFile)
            manager.closeActivePanelOrWindow()
            XCTAssertNil(project.dock.group(containing: tool.dockItem))
            XCTAssertTrue(project.tabs.contains { $0.content.id == browser.id })
            XCTAssertTrue(project.dock.activeMember?.isWorkspaceBlank == true)
            manager.closeActivePanelOrWindow()
            XCTAssertEqual(project.tabs.map(\.id), [workID])
        }
    }

    func testNestedLayoutObservationAndDragCancelPreserveUniqueOwners() async throws {
        let project = Project(customDirectory: "/fixture/dock observation", layout: .init())
        let browser = BrowserTab(initialFocus: .none)
        let pane = PaneTab(content: .browser(browser))
        project.append(pane)
        let webView = browser.webView
        let dock = project.dock
        let source = try XCTUnwrap(dock.group(containing: .tab(pane.id)))
        let destination = try XCTUnwrap(dock.group(containing: .files))
        let rootChanged = expectation(description: "Nested Dock root is observed without Project relay")
        withObservationTracking({ _ = project.dock.root.groups.flatMap(\.items) }) { rootChanged.fulfill() }
        var snapshotChanges = 0
        project.onSnapshotChange = { snapshotChanges += 1 }
        XCTAssertTrue(dock.move(.tab(pane.id), into: destination.id, edge: .bottom))
        await fulfillment(of: [rootChanged], timeout: 1)
        XCTAssertGreaterThan(snapshotChanges, 0)
        XCTAssertEqual(dock.workEntries.compactMap { $0.id.tabID }, [pane.id])
        XCTAssertTrue(browser.webView === webView)

        let dragging = DockTabDragCoordinator()
        let activityBeforePreview = dock.activeGroupID
        let moved = try XCTUnwrap(dock.group(containing: .tab(pane.id)))
        let bounds = CGRect(x: 100, y: 100, width: 1600, height: 800)
        let frame = try XCTUnwrap(DockLayout(dock.root, in: bounds).panes.first { $0.id == moved.id }).frame
        let positionChanged = expectation(description: "Only real drag preview changes are observed")
        withObservationTracking({ _ = dragging.position }) { positionChanged.fulfill() }
        dragging.setRootFrame(bounds)
        dragging.setTabFrame(CGRect(x: frame.minX, y: frame.minY, width: 120, height: 38), for: .tab(pane.id), in: moved.id, dock: dock)
        XCTAssertNil(dragging.position)
        dragging.begin(.files, dock: dock)
        dragging.update(.files, at: CGPoint(x: frame.minX + 1, y: frame.midY), dock: dock)
        XCTAssertEqual(dock.activeGroupID, activityBeforePreview)
        await fulfillment(of: [positionChanged], timeout: 1)
        XCTAssertEqual(dragging.position?.destination, moved.id)
        XCTAssertEqual(dragging.position?.edge, .left)
        dragging.cancel()
        XCTAssertEqual(dock.activeGroupID, activityBeforePreview)
        XCTAssertNil(dragging.position)
        XCTAssertTrue(dock.root.groups.contains { $0.items.contains(.files) })
        dragging.begin(.files, dock: dock)
        dragging.update(.files, at: CGPoint(x: frame.minX + 60, y: frame.minY + 18), dock: dock)
        XCTAssertEqual(dragging.position?.index, 1)
        XCTAssertEqual(dragging.insertionX(in: moved), frame.minX + 120)
        dragging.update(.files, at: CGPoint(x: frame.minX + 59, y: frame.minY + 18), dock: dock)
        XCTAssertEqual(dragging.position?.index, 0)
        XCTAssertEqual(dragging.insertionX(in: moved), frame.minX)
        dragging.finish(project: project)
        XCTAssertNil(dragging.position)
        XCTAssertEqual(dock.root.groups.flatMap(\.items).filter { $0 == .files }.count, 1)
        XCTAssertEqual(dock.group(containing: .files)?.id, moved.id)
        XCTAssertEqual(dock.activeGroupID, moved.id)
        XCTAssertEqual(dock.activeGroup?.selected, .files)
        XCTAssertNotEqual(source.id, moved.id)
        XCTAssertTrue(project.tabs.first === pane)
        XCTAssertTrue(browser.webView === webView)
    }

    func testDropInsertionUsesMountedTabRangeInsteadOfUnloadedTail() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let ids = (0..<120).map { _ in UUID() }
        let items = ids.map(DockItem.tab)
        dock.syncTabs(ids, near: nil)
        let group = try XCTUnwrap(dock.group(containing: items[0]))
        let dragging = DockTabDragCoordinator()
        let bounds = CGRect(x: 100, y: 100, width: 1600, height: 600)
        let frame = try XCTUnwrap(DockLayout(dock.root, in: bounds).panes.first { $0.id == group.id }).frame
        dragging.setRootFrame(bounds)
        for index in 20...25 {
            dragging.setTabFrame(CGRect(x: frame.minX + 40 + CGFloat(index - 20) * 60, y: frame.minY, width: 60, height: 38),
                                 for: items[index], in: group.id, dock: dock)
        }
        dragging.begin(.files, dock: dock)
        for (x, index, insertion) in [(41, 20, 40), (150, 22, 160), (410, 26, 400)] {
            dragging.update(.files, at: CGPoint(x: frame.minX + CGFloat(x), y: frame.minY + 18), dock: dock)
            XCTAssertEqual(dragging.position?.index, index)
            XCTAssertEqual(dragging.insertionX(in: group), frame.minX + CGFloat(insertion))
        }
        // A scroll/selection update changes insertion geometry, not ownership.
        for index in 20...25 {
            dragging.setTabFrame(nil, for: items[index], in: group.id, dock: dock)
        }
        dragging.setTabFrame(CGRect(x: frame.minX + 40, y: frame.minY, width: 60, height: 38),
                             for: items[26], in: group.id, dock: dock)
        dock.select(items[26], activating: false)
        dragging.update(.files, at: CGPoint(x: frame.minX + 75, y: frame.minY + 18), dock: dock)
        XCTAssertEqual(dragging.position?.index, 27)
        XCTAssertEqual(dragging.position?.items, [.files])
        dragging.cancel()
    }

    func testDockLayoutPartitionsEveryNestedGroupAndKeepsIdentitiesOnResize() throws {
        let a = DockGroup(items: [])
        let b = DockGroup(items: [.files])
        let c = DockGroup(items: [.git])
        let vertical = DockSplit(axis: .vertical, fraction: 0.25, first: .group(b), second: .group(c))
        let outer = DockSplit(axis: .horizontal, fraction: 0.4, first: .group(a), second: .split(vertical))
        let root = DockNode.split(outer)
        let bounds = CGRect(x: 13, y: 27, width: 1001, height: 801)
        let initial = DockLayout(root, in: bounds)
        XCTAssertEqual(initial.panes.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(initial.panes.map(\.frame), [
            CGRect(x: 13, y: 27, width: 400, height: 801),
            CGRect(x: 414, y: 27, width: 600, height: 200),
            CGRect(x: 414, y: 228, width: 600, height: 600)
        ])
        XCTAssertEqual(Set(initial.dividers.map(\.id)), [outer.id, vertical.id])
        let resized = DockLayout(root, in: bounds, resizing: (vertical.id, 0.75))
        XCTAssertEqual(resized.panes.map(\.id), initial.panes.map(\.id))
        XCTAssertEqual(resized.panes[0].frame, initial.panes[0].frame)
        XCTAssertEqual(resized.panes[1].frame.height, 600)
        XCTAssertEqual(resized.panes[2].frame.height, 200)
        XCTAssertEqual(resized.panes[2].frame.maxY, bounds.maxY)
        let collapsed = DockLayout(DockNode.split(DockSplit(id: outer.id, axis: .horizontal,
            fraction: outer.fraction, first: .group(a), second: .group(b))), in: bounds)
        XCTAssertEqual(collapsed.panes.map(\.id), [a.id, b.id])
        XCTAssertEqual(collapsed.panes[1].frame, CGRect(x: 414, y: 27, width: 600, height: 801))
    }

    func testSideRegionsFollowAllTabsAndContinuousEdges() {
        let files = DockGroup(items: [.files])
        let git = DockGroup(items: [.git])
        let work = DockGroup(items: [.tab(UUID())])
        let mixed = DockGroup(items: [.files, .tab(UUID())], selected: .files)
        let empty = DockGroup(items: [])
        func split(_ a: DockNode, _ b: DockNode, _ axis: DockAxis = .horizontal) -> DockNode {
            .split(DockSplit(axis: axis, fraction: 0.5, first: a, second: b))
        }
        func check(_ node: DockNode, left: [DockGroup] = [], right: [DockGroup] = [], line: UInt = #line) {
            XCTAssertEqual(node.sideGroups(.left), Set(left.map(\.id)), line: line)
            XCTAssertEqual(node.sideGroups(.right), Set(right.map(\.id)), line: line)
        }
        check(.group(work))
        check(.group(files))
        check(split(.group(files), .group(git)))
        check(split(.group(files), .group(work)), left: [files])
        check(split(.group(work), .group(files)), right: [files])
        check(split(.group(empty), .group(files)), right: [files])
        check(split(.group(work), .group(files), .vertical))
        check(split(.group(work), .group(mixed)))
        check(split(.group(mixed), .group(git)), right: [git])
        check(split(.group(work), split(.group(files), .group(git))), right: [files, git])
        check(split(split(.group(files), .group(git)), .group(work)), left: [files, git])
        check(split(.group(work), split(.group(files), .group(git), .vertical)), right: [files, git])
        check(split(.group(files), split(.group(work), .group(git))), left: [files], right: [git])
        check(split(.group(work), split(.group(files), .group(mixed))))
        check(split(split(.group(work), .group(files)), split(.group(empty), .group(git)), .vertical), right: [files, git])
        check(split(split(.group(work), .group(files)), .group(empty), .vertical))
        check(split(.group(work), .group(DockGroup(items: [.filePreview(UUID())]))))
    }

    func testFoldingSidesKeepsOriginalTreeAndReleasesOnlyWorkWidth() throws {
        let layout = DockWindowLayout()
        let dock = DockWorkspaceModel(layout: layout)
        let id = UUID()
        dock.syncTabs([id], near: nil)
        let left = try XCTUnwrap(dock.group(containing: .files))
        let work = try XCTUnwrap(dock.group(containing: .tab(id)))
        let right = try XCTUnwrap(dock.group(containing: .git))
        dock.select(.git)
        let before = dock.root
        let originalStructure = layout.root
        let originalSaved = dock.snapshot(tabIDs: [id])
        let bounds = CGRect(x: 13, y: 21, width: 1201, height: 801)
        let full = DockLayout(before, in: bounds)
        let originalLeft = try XCTUnwrap(full.panes.first { $0.id == left.id })
        let originalRight = try XCTUnwrap(full.panes.first { $0.id == right.id })
        let originalWork = try XCTUnwrap(full.panes.first { $0.id == work.id })
        var saves = 0
        dock.onSnapshotChange = { saves += 1 }
        dock.selectForContextMenu(.git)
        dock.toggleSide(.right)
        XCTAssertEqual(dock.hiddenGroupIDs, [right.id])
        XCTAssertEqual(dock.activeGroupID, work.id)
        XCTAssertNil(dock.contextTarget)
        var visible = DockLayout(dock.root, in: bounds, hiddenGroupIDs: dock.hiddenGroupIDs)
        XCTAssertEqual(visible.panes.map(\.id), [left.id, work.id])
        XCTAssertEqual(visible.panes.first?.frame, originalLeft.frame)
        XCTAssertEqual(visible.panes.last?.frame.minX, originalWork.frame.minX)
        XCTAssertEqual(visible.panes.last?.frame.maxX, bounds.maxX)
        dock.toggleSide(.left)
        visible = DockLayout(dock.root, in: bounds, hiddenGroupIDs: dock.hiddenGroupIDs)
        XCTAssertEqual(visible.panes.map(\.id), [work.id])
        XCTAssertEqual(visible.panes.first?.frame, bounds)
        XCTAssertEqual(visible.allPanes.map(\.id), full.panes.map(\.id))
        XCTAssertEqual(visible.allPanes.filter { !$0.isVisible }.map(\.frame), [originalLeft.frame, originalRight.frame])
        XCTAssertTrue(visible.dividers.isEmpty)
        XCTAssertEqual(dock.root, before)
        XCTAssertEqual(layout.root, originalStructure)
        XCTAssertEqual(dock.snapshot(tabIDs: [id]), originalSaved)
        XCTAssertEqual(saves, 0)
        dock.toggleSide(.right)
        visible = DockLayout(dock.root, in: bounds, hiddenGroupIDs: dock.hiddenGroupIDs)
        XCTAssertEqual(visible.panes.map(\.id), [work.id, right.id])
        XCTAssertEqual(visible.panes.last?.frame, originalRight.frame)
        XCTAssertEqual(visible.panes.first?.frame.minX, bounds.minX)
        XCTAssertEqual(visible.panes.first?.frame.maxX, originalWork.frame.maxX)
        dock.toggleSide(.left)
        XCTAssertTrue(dock.hiddenGroupIDs.isEmpty)
        XCTAssertEqual(DockLayout(dock.root, in: bounds).panes.map(\.frame), full.panes.map(\.frame))
        XCTAssertEqual(dock.group(containing: .git)?.selected, .git)
        XCTAssertEqual(dock.activeGroupID, work.id, "Expanding must not steal focus")
        XCTAssertEqual(saves, 0)
    }

    func testSideVisibilityTracksExplicitSelectionLayoutChangesAndProjectIsolation() throws {
        let layout = DockWindowLayout()
        let first = DockWorkspaceModel(layout: layout)
        let second = DockWorkspaceModel(layout: layout)
        let right = try XCTUnwrap(first.group(containing: .git))
        let left = try XCTUnwrap(first.group(containing: .files))
        first.toggleSide(.right)
        XCTAssertEqual(first.hiddenGroupIDs, [right.id])
        XCTAssertTrue(second.hiddenGroupIDs.isEmpty)
        first.select(.git)
        XCTAssertTrue(first.hiddenGroupIDs.isEmpty)
        XCTAssertEqual(first.activeGroupID, right.id)
        first.toggleSide(.right)
        let previous = first.activeGroup?.selected
        var changes: [(DockItem?, DockItem?)] = []
        first.onActiveItemChange = { changes.append(($0, $1)) }
        first.select(.git)
        XCTAssertTrue(first.hiddenGroupIDs.isEmpty, "An already displayed tool must reopen its folded region")
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.0, previous)
        XCTAssertEqual(changes.first?.1, .git)
        first.onActiveItemChange = nil
        first.toggleSide(.right)
        first.toggleSide(.left)
        let id = UUID()
        XCTAssertTrue(first.place(.tab(id), in: right.id))
        XCTAssertEqual(first.hiddenGroupIDs, [left.id])
        XCTAssertTrue(first.root.sideGroups(.right).isEmpty)
        first.select(.git)
        XCTAssertTrue(first.root.sideGroups(.right).isEmpty, "Selecting a tool cannot turn a mixed group into a side")
        first.syncTabs([], near: nil)
        XCTAssertEqual(first.root.sideGroups(.right), [right.id])
        XCTAssertEqual(first.hiddenGroupIDs, [left.id], "A newly eligible region must not inherit an obsolete fold")
        first.restore(first.snapshot(tabIDs: []), tabIDs: [])
        XCTAssertTrue(first.hiddenGroupIDs.isEmpty)
        first.toggleSide(.left)
        first.closeLayoutItems([.files])
        XCTAssertTrue(first.hiddenGroupIDs.isEmpty)
        XCTAssertTrue(first.root.sideGroups(.left).isEmpty)
    }

    func testFoldedSideHitTestingUsesTheVisibleWorkPartition() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let id = UUID()
        dock.syncTabs([id], near: nil)
        let work = try XCTUnwrap(dock.group(containing: .tab(id)))
        let right = try XCTUnwrap(dock.group(containing: .git))
        let bounds = CGRect(x: 100, y: 100, width: 1200, height: 800)
        let dragging = DockTabDragCoordinator()
        dragging.setRootFrame(bounds)
        dock.toggleSide(.right)
        dragging.begin(.tab(id), dock: dock)
        dragging.update(.tab(id), at: CGPoint(x: bounds.maxX - 8, y: bounds.midY), dock: dock)
        XCTAssertEqual(dragging.position?.destination, work.id)
        XCTAssertEqual(dragging.position?.edge, .right)
        dragging.cancel()
        dragging.begin(.git, dock: dock)
        dragging.update(.git, at: CGPoint(x: bounds.midX, y: bounds.midY), dock: dock)
        XCTAssertNil(dragging.position, "A folded native tool must not be a drag source")
        dock.toggleSide(.right)
        dragging.begin(.tab(id), dock: dock)
        dragging.update(.tab(id), at: CGPoint(x: bounds.maxX - 8, y: bounds.midY), dock: dock)
        XCTAssertEqual(dragging.position?.destination, right.id)
    }

    func testDefaultLayoutAndDropHitTesting() throws {
        let frame = CGRect(x: 10, y: 20, width: 300, height: 300)
        XCTAssertEqual(DockDropHitTest.edge(at: CGPoint(x: 12, y: 170), in: frame), .left)
        XCTAssertEqual(DockDropHitTest.edge(at: CGPoint(x: 308, y: 170), in: frame), .right)
        XCTAssertEqual(DockDropHitTest.edge(at: CGPoint(x: 160, y: 60), in: frame), .top)
        XCTAssertEqual(DockDropHitTest.edge(at: CGPoint(x: 160, y: 317), in: frame), .bottom)
        XCTAssertNil(DockDropHitTest.edge(at: CGPoint(x: 160, y: 170), in: frame))
        XCTAssertNil(DockDropHitTest.edge(at: CGPoint(x: 12, y: 25), in: frame))
        for scale: CGFloat in [0.75, 1, 32.0 / 17] {
            let metrics = DockMetrics(scale: scale)
            let contentTop = frame.minY + metrics.headerHeight
            XCTAssertNil(DockDropHitTest.edge(at: CGPoint(x: 160, y: contentTop - 0.5), in: frame,
                                              headerHeight: metrics.headerHeight))
            XCTAssertEqual(DockDropHitTest.edge(at: CGPoint(x: 160, y: contentTop + 0.5), in: frame,
                                                headerHeight: metrics.headerHeight), .top)
        }

        let dock = DockWorkspaceModel(layout: .init())
        let groups = dock.root.groups
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].items, [.files])
        XCTAssertEqual(groups[1].items, [.workspaceBlank(groups[1].id)])
        XCTAssertEqual(groups[2].items, [.git])
        XCTAssertEqual(groups[2].selected, .git)

        guard case .split(let outer) = dock.root,
              case .split(let inner) = outer.second else {
            return XCTFail("Expected default nested horizontal split")
        }
        XCTAssertEqual(outer.fraction, 0.24, accuracy: 0.0001)
        XCTAssertEqual(inner.fraction, 0.52 / 0.76, accuracy: 0.0001)
    }

    func testMoveReorderSnapshotAndRestore() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let initialGroups = dock.root.groups
        let center = initialGroups[1].id
        let projects = initialGroups[0].id
        let a = UUID(), b = UUID(), c = UUID()

        dock.syncTabs([a, b], near: nil)
        XCTAssertEqual(dock.root.group(id: center)?.items, [.tab(a), .tab(b)])
        XCTAssertTrue(dock.move(.git, into: center, edge: .bottom))
        XCTAssertEqual(dock.root.groups.count, 3)
        XCTAssertTrue(dock.move(.git, into: projects))
        XCTAssertEqual(dock.root.groups.count, 2)

        dock.syncTabs([a, b, c], near: b)
        XCTAssertTrue(dock.move(.tab(a), into: center, index: 2))
        XCTAssertEqual(dock.root.group(id: center)?.items, [.tab(b), .tab(a), .tab(c)])
        XCTAssertTrue(dock.move(.tab(c), into: center, index: 0))
        XCTAssertEqual(dock.workEntries.compactMap { $0.id.tabID }, [c, b, a])

        let data = try JSONEncoder().encode(dock.snapshot(tabIDs: [a, b, c]))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("region"))
        let saved = try JSONDecoder().decode([DockSavedGroup].self, from: data)
        let restored = DockWorkspaceModel(layout: .init())
        restored.layout.root = dock.layout.root
        restored.restore(saved, tabIDs: [a, b, c])
        XCTAssertEqual(restored.workEntries.compactMap { $0.id.tabID }, [c, b, a])
        XCTAssertFalse(restored.move(.files, into: UUID()))
    }

    func testNestedResizeKeepsContent() throws {
        let dock = DockWorkspaceModel(layout: .init())
        let first = try XCTUnwrap(dock.root.groups.first?.id)
        XCTAssertTrue(dock.move(.git, into: first, edge: .top))
        guard case .split(let outer) = dock.root,
              case .split(let inner) = outer.first else {
            return XCTFail("Expected nested split")
        }
        dock.layout.resize(outer.id, to: 0.25)
        dock.layout.resize(inner.id, to: 0.65)
        XCTAssertNotNil(dock.group(containing: .files))
    }
}

// Exercise window-owned command permission without taking the desktop's key focus.
@MainActor
private final class FileMenuTestWindow: NSWindow {
    var permitsKey = false
    override var isKeyWindow: Bool { permitsKey }
}

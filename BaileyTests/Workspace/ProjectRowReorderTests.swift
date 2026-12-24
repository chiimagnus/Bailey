import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class ProjectRowReorderTests: XCTestCase {
    private let application = WorkspaceApplication()

    func testNativeProjectRootMenusKeepProjectCommandsWithoutDisclosure() async throws {
        let owner = application.makeWindow()
        defer { owner.windowClosed() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = try ["Alpha", "Beta"].map { name in
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            return Project(customDirectory: directory.path, layout: owner.dockLayout)
        }
        owner.projects = projects
        owner.selectProject(id: try XCTUnwrap(projects.first?.id))
        projects[0].filesRootExpanded = true
        projects[1].filesRootExpanded = false

        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 320, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: ProjectFilesPanel(manager: owner, git: owner.git))
        host.sizingOptions = []
        window.contentView = host
        owner.attach(to: window)
        window.orderBack(nil)
        let close = String(localized: "Close Project", table: "Sidebar")
        func projectMenus(in view: NSView) -> [[String]] {
            if let menu = (view as? ContextMenuClickView)?.makeOwnedMenu?() {
                menu.update()
                let titles = menu.items.map(\.title)
                if titles.contains(close) { return [titles] }
            }
            return view.subviews.flatMap(projectMenus(in:))
        }
        var menus: [[String]] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            host.layoutSubtreeIfNeeded()
            menus = projectMenus(in: host)
            if menus.count == projects.count { break }
            try await Task.sleep(for: .milliseconds(20))
        } while .now < deadline
        XCTAssertEqual(menus.count, projects.count)
        let expected = [
            String(localized: "New File…", table: "Sidebar"),
            String(localized: "New Folder…", table: "Sidebar"),
            String(localized: "Reveal in Finder", table: "Sidebar"),
            close
        ]
        for titles in menus {
            XCTAssertTrue(expected.allSatisfy(titles.contains))
            XCTAssertFalse(titles.contains { $0.hasPrefix("Expand") || $0.hasPrefix("Collapse")
                || $0.hasPrefix("展开") || $0.hasPrefix("折叠") }, "\(titles)")
        }
        XCTAssertEqual(projects.map(\.filesRootExpanded), [true, false])
    }

    func testProjectRowsPreviewAndCommitTheSameOrder() {
        let owner = application.makeWindow()
        let projects = ["A", "B", "C"].map { Project(customDirectory: "/fixture/" + $0, layout: owner.dockLayout) }
        let ids = projects.map(\.id)
        owner.projects = projects
        owner.selectProject(id: ids[1])
        var drag = fixture(ids)
        drag.update(ids[0], at: CGPoint(x: 40, y: 100), ids: ids)
        let offsets = drag.previewOffsets(owner.projects.map(\.id))
        let preview = ids.sorted {
            drag.frames[$0]!.top + offsets[$0, default: 0] < drag.frames[$1]!.top + offsets[$1, default: 0]
        }
        XCTAssertEqual(preview, [ids[1], ids[2], ids[0]])
        XCTAssertEqual(offsets[ids[0]], 80)
        XCTAssertEqual(offsets[ids[1]], -40)
        XCTAssertEqual(drag.frames[ids[0]]?.slot, 0, "Preview does not move the hit geometry")
        XCTAssertEqual(owner.makeWindowSnapshot().snapshot.projects.map(\.customDirectory),
                       projects.map(\.customDirectory))

        // Reflow may not have published new row frames at the instant of release.
        let target = drag.finish(ids[0], at: CGPoint(x: 40, y: 100), ids: ids)
        XCTAssertEqual(target, ids[2])
        if let target { XCTAssertTrue(owner.moveProject(ids[0], to: target)) }
        XCTAssertEqual(owner.projects.map(\.id), preview)
        XCTAssertEqual(owner.selectedProjectID, ids[1])
        XCTAssertTrue(drag.previewOffsets(owner.projects.map(\.id)).isEmpty)
    }

    func testExpandedRootPreviewMovesTheWholeSection() {
        let layout = DockWindowLayout()
        let projects = ["A", "B", "C"].map { Project(customDirectory: "/fixture/" + $0, layout: layout) }
        let ids = projects.map(\.id)
        var drag = RowReorder()
        for (index, height) in [200.0, 30.0, 90.0].enumerated() {
            let top = [0.0, 200.0, 230.0][index]
            drag.frames[ids[index]] = .init(slot: index, top: top,
                bounds: CGRect(x: 0, y: top, width: 200, height: height), height: height)
        }
        drag.update(ids[0], at: CGPoint(x: 50, y: 250), ids: ids)
        let offsets = drag.previewOffsets(ids)
        XCTAssertEqual(offsets[ids[0]], 120)
        XCTAssertEqual(offsets[ids[1]], -200)
        XCTAssertEqual(offsets[ids[2]], -200)
        XCTAssertTrue(drag.previewOffsets(Array(ids.dropLast())).isEmpty)
    }

    func testVariableHeightPreviewsMatchEveryInsertionLayout() {
        let ids = (0..<4).map { _ in UUID() }
        let heights: [CGFloat] = [200, 30, 90, 54]
        let gap: CGFloat = 4
        var original = RowReorder()
        var top: CGFloat = 0
        for (index, id) in ids.enumerated() {
            original.frames[id] = .init(slot: index, top: top,
                bounds: CGRect(x: 25, y: top, width: 240, height: heights[index]), height: heights[index])
            top += heights[index] + gap
        }
        for (start, id) in ids.enumerated() {
            for (slot, target) in ids.enumerated() {
                var drag = original
                let point = CGPoint(x: 40, y: original.frames[target]!.bounds.midY)
                drag.update(id, at: point, ids: ids)
                let offsets = drag.previewOffsets(ids)
                var expected = ids
                expected.remove(at: start)
                expected.insert(id, at: slot)
                var expectedTop: CGFloat = 0
                for item in expected {
                    let frame = original.frames[item]!
                    XCTAssertEqual(frame.top + offsets[item, default: 0], expectedTop)
                    expectedTop += frame.height + gap
                }
                XCTAssertEqual(drag.finish(id, at: point, ids: ids), start == slot ? nil : target)
            }
        }
    }

    func testOutsideReleaseAndStaleListsCannotCommit() {
        let ids = [UUID(), UUID(), UUID()]
        for (point, current) in [
            (CGPoint(x: 5, y: 100), ids),
            (CGPoint(x: 40, y: 130), ids),
            (CGPoint(x: 40, y: 100), [ids[0], ids[2]])
        ] {
            var drag = fixture(ids)
            drag.update(ids[0], at: CGPoint(x: 40, y: 100), ids: ids)
            XCTAssertNil(drag.finish(ids[0], at: point, ids: current))
            XCTAssertNil(drag.source)
        }
    }

    func testSpacePreviewReversesWithoutChangingCommittedOrder() throws {
        let owner = application.makeWindow()
        defer { owner.windowClosed() }
        let first = owner.selectedSpaceID
        let second = try XCTUnwrap(owner.addSpace(named: "Design", icon: "folder"))
        let third = try XCTUnwrap(owner.addSpace(named: "Research", icon: "book"))
        owner.selectSpace(second)
        let ids = [first, second, third]
        XCTAssertEqual(owner.spaces.map(\.id), ids)
        var drag = fixture(ids)
        func visibleOrder() -> [UUID] {
            let offsets = drag.previewOffsets(owner.spaces.map(\.id))
            return ids.sorted {
                drag.frames[$0]!.top + offsets[$0, default: 0] < drag.frames[$1]!.top + offsets[$1, default: 0]
            }
        }

        drag.update(third, at: CGPoint(x: 40, y: 20), ids: ids)
        XCTAssertEqual(visibleOrder(), [third, first, second])
        XCTAssertEqual(drag.previewOffsets(ids)[third], -80)
        drag.update(third, at: CGPoint(x: 40, y: 60), ids: ids)
        XCTAssertEqual(visibleOrder(), [first, third, second])
        drag.update(third, at: CGPoint(x: 40, y: 100), ids: ids)
        XCTAssertEqual(visibleOrder(), ids)
        drag.update(third, at: CGPoint(x: 40, y: 20), ids: ids)
        XCTAssertEqual(owner.spaces.map(\.id), ids)
        XCTAssertEqual(owner.selectedSpaceID, second)
        XCTAssertNil(drag.finish(third, at: CGPoint(x: 5, y: 20), ids: ids))
        XCTAssertEqual(visibleOrder(), ids)

        drag.update(third, at: CGPoint(x: 40, y: 20), ids: ids)
        let preview = visibleOrder()
        let target = try XCTUnwrap(drag.finish(third, at: CGPoint(x: 40, y: 20), ids: ids))
        XCTAssertTrue(owner.moveSpace(third, to: target))
        XCTAssertEqual(owner.spaces.map(\.id), preview)
        XCTAssertEqual(owner.selectedSpaceID, second)
        XCTAssertFalse(owner.canRemoveSpace(first))
        XCTAssertTrue(drag.previewOffsets(preview).isEmpty)
    }

    func testHitGeometryIgnoresRowsFromAnotherListAndStaleSlots() {
        let ids = [UUID(), UUID(), UUID()]
        var drag = fixture(ids)
        let unrelated = UUID()
        drag.frames[unrelated] = .init(slot: 1, top: 180,
            bounds: CGRect(x: 25, y: 180, width: 240, height: 38), height: 38)
        drag.update(ids[0], at: CGPoint(x: 40, y: 200), ids: ids)
        XCTAssertTrue(drag.previewOffsets(ids).isEmpty)
        XCTAssertNil(drag.finish(ids[0], at: CGPoint(x: 40, y: 200), ids: ids))

        drag = fixture(ids)
        drag.frames[ids[1]] = .init(slot: 2, top: 40,
            bounds: CGRect(x: 25, y: 40, width: 240, height: 38), height: 38)
        drag.update(ids[0], at: CGPoint(x: 40, y: 60), ids: ids)
        XCTAssertTrue(drag.previewOffsets(ids).isEmpty)
        XCTAssertNil(drag.finish(ids[0], at: CGPoint(x: 40, y: 60), ids: ids))
    }

    func testProjectRootSelectionUsesStableIDsAndIndependentContextTargets() {
        let order = (0..<5).map { _ in UUID() }
        let a = order[0], b = order[1], c = order[2], d = order[3], e = order[4]
        var selection = ProjectRootSelection()
        selection.select(a, in: order)
        selection.select(e, in: order, toggling: true)
        selection.select(c, in: order, extending: true)
        XCTAssertEqual(selection.ids, [a, c, d, e])
        selection.select(d, in: order, extending: true)
        XCTAssertEqual(selection.ids, [a, d, e])
        XCTAssertEqual(selection.contextIDs(for: d), [a, d, e])
        XCTAssertEqual(selection.contextIDs(for: b), [b])
        selection.select(a, in: order, toggling: true)
        XCTAssertEqual(selection.ids, [d, e])
        selection.extendKeyboard(from: d, to: e)
        XCTAssertEqual(selection.ids, [e])
        selection.retain([a, b, c, d])
        XCTAssertTrue(selection.ids.isEmpty)
        selection.selectAll(in: [a, b, c])
        XCTAssertEqual(selection.ids, [a, b, c])
        selection.clear()
        XCTAssertTrue(selection.ids.isEmpty)
    }

    func testWindowTabsKeepDisplayedProjectRowsAvailableWithoutChangingTheirActionOwner() async throws {
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.filesRootExpanded = true
        let synced = await project.syncFiles { manager.selectedProject === project }
        XCTAssertEqual(synced, project.panelContext.identity)

        manager.showWindowTabs()
        XCTAssertNil(manager.selectedProject)
        XCTAssertTrue(manager.windowTabs.dock.isMemberVisible(.files))
        let target = ProjectFilesTarget(manager: manager, project: project, git: manager.git)
        XCTAssertTrue(target.isAvailable)
        XCTAssertFalse(target.isCurrent, "Presentation is not permission to act in the project")
        XCTAssertTrue(target.activate())
        XCTAssertTrue(manager.selectedProject === project)
        XCTAssertTrue(target.isCurrent)
    }

    func testExplorerNavigationIncludesRootsAndVisibleFilesWithoutSwitchingProjects() async throws {
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = ["A", "B", "C"].map { Project(customDirectory: root.appendingPathComponent($0).path, layout: manager.dockLayout) }
        for project in projects {
            let directory = URL(fileURLWithPath: project.customDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in ["a.txt", "b.txt"] {
                try Data().write(to: directory.appendingPathComponent(name))
            }
            await project.fileTree.sync(root: project.customDirectory, backend: LocalWorkspaceBackend.shared)
            project.filesRootExpanded = true
        }
        manager.projects = projects
        manager.selectProject(id: projects[0].id)
        projects[1].filesRootExpanded = false
        let a = projects[0], b = projects[1], c = projects[2]
        var cursor = ProjectFilesCursor.root(a)
        cursor = cursor.moving(by: 1, in: projects)
        XCTAssertEqual(cursor, .file(a))
        XCTAssertEqual(a.fileTree.selectedPath, a.customDirectory + "/a.txt")
        XCTAssertTrue(a.fileTree.selectedPaths.isEmpty)
        cursor = cursor.moving(by: 1, in: projects)
        XCTAssertEqual(a.fileTree.selectedPath, a.customDirectory + "/b.txt")
        cursor = cursor.moving(by: 1, in: projects, extending: true)
        XCTAssertEqual(cursor, .file(a), "Shift must not select another project root")
        cursor = cursor.moving(by: 1, in: projects)
        XCTAssertEqual(cursor, .root(b))
        cursor = cursor.moving(by: 1, in: projects)
        XCTAssertEqual(cursor, .root(c), "A collapsed root contributes no hidden rows")
        cursor = cursor.moving(by: 1, in: projects)
        XCTAssertEqual(cursor, .file(c))
        XCTAssertEqual(c.fileTree.selectedPath, c.customDirectory + "/a.txt")
        cursor = cursor.moving(by: 100, in: projects)
        XCTAssertEqual(c.fileTree.selectedPath, c.customDirectory + "/b.txt")
        cursor = cursor.moving(by: -100, in: projects)
        XCTAssertEqual(cursor, .root(a))
        XCTAssertNil(a.fileTree.selectedPath)
        XCTAssertEqual(manager.selectedProjectID, a.id)
    }

    private func fixture(_ ids: [UUID]) -> RowReorder {
        var drag = RowReorder()
        for (slot, id) in ids.enumerated() {
            let top = CGFloat(slot * 40)
            drag.frames[id] = .init(slot: slot, top: top, bounds: CGRect(x: 25, y: top, width: 240, height: 38), height: 38)
        }
        return drag
    }
}

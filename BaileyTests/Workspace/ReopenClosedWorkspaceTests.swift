import XCTest
@testable import Bailey

@MainActor
final class ReopenClosedWorkspaceTests: XCTestCase {
    func testUserCloseReopensInItsOwningWindowWithoutDuplicatingAnAlreadyOpenedFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("keep.txt")
        try Data("original".utf8).write(to: url)
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        let other = application.makeWindow()
        defer { window.windowClosed(); other.windowClosed() }
        window.addLocalFolders([root])
        let project = try XCTUnwrap(window.selectedProject)
        project.openFile(url.path)
        let first = try XCTUnwrap(project.tabs.first)
        project.closePanels([.tab(first.id)])
        let blank = try XCTUnwrap(project.tabs.first)
        XCTAssertTrue(blank.content.isBlank)
        project.close(blank)
        XCTAssertTrue(window.canReopenLastClosed)
        XCTAssertFalse(other.reopenLastClosed())
        XCTAssertTrue(window.reopenLastClosed())
        let reopened = try XCTUnwrap(project.tabs.first)
        XCTAssertNotEqual(reopened.id, first.id)
        guard case .file(let model) = reopened.content else { return XCTFail("Expected a file tab") }
        XCTAssertEqual(model.path, url.path)
        XCTAssertEqual(project.selectedTabID, reopened.id)

        project.closePanels([.tab(reopened.id)])
        project.close(try XCTUnwrap(project.tabs.first(where: { $0.content.isBlank })))
        project.openFile(url.path)
        let alreadyOpen = try XCTUnwrap(project.tabs.first)
        XCTAssertTrue(window.reopenLastClosed())
        XCTAssertEqual(project.tabs.map(\.id), [alreadyOpen.id])
        XCTAssertFalse(window.canReopenLastClosed)

        project.close(alreadyOpen)  // File removal and other system callers must not write close history.
        XCTAssertFalse(window.reopenLastClosed())
        XCTAssertEqual(try Data(contentsOf: url), Data("original".utf8))
    }

    func testReopensProjectWithItsTabsThenResolvesEarlierClosedTab() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let older = root.appendingPathComponent("older.txt")
        let current = root.appendingPathComponent("current.txt")
        try Data("older".utf8).write(to: older)
        try Data("current".utf8).write(to: current)
        let app = WorkspaceApplication()
        let window = app.makeWindow()
        defer { window.windowClosed() }
        window.addLocalFolders([root])
        let initial = try XCTUnwrap(window.selectedProject)
        initial.openFile(older.path)
        initial.closePanels([.tab(try XCTUnwrap(initial.selectedTabID))])
        initial.close(try XCTUnwrap(initial.tabs.first(where: { $0.content.isBlank })))
        initial.openFile(current.path)
        window.close(initial)

        XCTAssertTrue(window.projects.isEmpty)
        XCTAssertTrue(window.reopenLastClosed())
        let restored = try XCTUnwrap(window.selectedProject)
        XCTAssertNotEqual(initial.id, restored.id)
        XCTAssertEqual(restored.tabs.count, 1)
        guard let tab = restored.tabs.first, case .file(let model) = tab.content else {
            return XCTFail("Expected the current file tab")
        }
        XCTAssertEqual(model.path, current.path)
        XCTAssertTrue(window.reopenLastClosed())
        XCTAssertEqual(restored.tabs.count, 2)
        XCTAssertEqual(Set(restored.tabs.compactMap { tab -> String? in
            if case .file(let file) = tab.content { return file.path }
            return nil
        }),
                       Set([older.path, current.path]))
        XCTAssertFalse(window.reopenLastClosed())
    }

    func testReopeningUsesAnAlreadyAddedProjectWithoutReplacingItsTabs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = WorkspaceApplication()
        let window = app.makeWindow()
        defer { window.windowClosed() }
        window.addLocalFolders([root])
        let initial = try XCTUnwrap(window.selectedProject)
        window.close(initial)
        window.addLocalFolders([root])
        let replacement = try XCTUnwrap(window.selectedProject)
        XCTAssertTrue(window.reopenLastClosed())
        XCTAssertEqual(window.projects.map(\.id), [replacement.id])
        XCTAssertFalse(window.reopenLastClosed())
    }

    func testClosingUngroupedProjectsUsesVisibleOrderBetweenSpaces() throws {
        try XCTSkipUnless(!AppSettings.shared.spacesEnabled, "Run with the isolated default: Spaces disabled")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folders = ["first", "middle", "last"].map { root.appendingPathComponent($0) }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }

        for (closedIndex, nextIndex) in [(0, 1), (1, 2), (2, 1)] {
            let app = WorkspaceApplication()
            let owner = app.makeWindow()
            defer { owner.windowClosed() }
            owner.addLocalFolders(folders)
            let initial = owner.displayedProjects
            XCTAssertEqual(initial.map(\.customDirectory), folders.map(\.path))
            let defaultSpace = owner.selectedSpaceID
            let secondSpace = try XCTUnwrap(owner.addSpace(named: "Second", icon: "🐶"))
            owner.moveProject(initial[1].id, toSpace: secondSpace)
            owner.selectSpace(defaultSpace)
            owner.selectProject(id: initial[closedIndex].id)
            owner.close(initial[closedIndex])
            XCTAssertEqual(owner.selectedProjectID, initial[nextIndex].id)
            XCTAssertTrue(owner.reopenLastClosed())
            XCTAssertEqual(owner.displayedProjects.map(\.customDirectory), folders.map(\.path))
        }
    }

    func testDeletedSpaceRestoresProjectsAndEarlierClosedProjectWithoutReusingOldIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let activeRoot = root.appendingPathComponent("active")
        let olderRoot = root.appendingPathComponent("older")
        defer { try? FileManager.default.removeItem(at: root) }
        for url in [activeRoot, olderRoot] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let bytes = activeRoot.appendingPathComponent("original.txt")
        try Data("original".utf8).write(to: bytes)
        let app = WorkspaceApplication()
        let owner = app.makeWindow()
        let other = app.makeWindow()
        defer { owner.windowClosed(); other.windowClosed() }
        let defaultID = owner.selectedSpaceID
        let spaceID = try XCTUnwrap(owner.addSpace(named: "Studio", icon: "🎹"))
        owner.addLocalFolders([olderRoot, activeRoot], toSpace: spaceID)
        owner.selectSpace(spaceID)
        let older = try XCTUnwrap(owner.projects.first(where: { $0.customDirectory == olderRoot.path }))
        let active = try XCTUnwrap(owner.projects.first(where: { $0.customDirectory == activeRoot.path }))
        owner.close(older)
        owner.selectProject(id: active.id)
        active.openFile(bytes.path)

        let removed = await owner.removeSpace(spaceID)
        XCTAssertTrue(removed)
        XCTAssertEqual(owner.selectedSpaceID, defaultID)
        XCTAssertFalse(other.reopenLastClosed())
        XCTAssertTrue(owner.reopenLastClosed())
        let restored = try XCTUnwrap(owner.selectedSpace)
        XCTAssertNotEqual(restored.id, spaceID)
        XCTAssertEqual(restored.name, "Studio")
        XCTAssertEqual(restored.icon, "🎹")
        XCTAssertEqual(owner.selectedProject?.customDirectory, activeRoot.path)
        XCTAssertEqual(owner.selectedProject?.tabs.count, 1)
        owner.addLocalFolders([olderRoot], toSpace: spaceID)
        XCTAssertEqual(owner.projects(inSpace: restored.id).count, 1)
        XCTAssertTrue(owner.reopenLastClosed())
        XCTAssertEqual(owner.projects(inSpace: restored.id).map(\.customDirectory), [olderRoot.path, activeRoot.path])
        XCTAssertFalse(owner.reopenLastClosed())
        XCTAssertEqual(try String(contentsOf: bytes, encoding: .utf8), "original")
    }
}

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
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertTrue(window.canReopenLastClosed)
        XCTAssertFalse(other.reopenLastClosed())
        XCTAssertTrue(window.reopenLastClosed())
        let reopened = try XCTUnwrap(project.tabs.first)
        XCTAssertNotEqual(reopened.id, first.id)
        guard case .file(let model) = reopened.content else { return XCTFail("Expected a file tab") }
        XCTAssertEqual(model.path, url.path)
        XCTAssertEqual(project.selectedTabID, reopened.id)

        project.closePanels([.tab(reopened.id)])
        project.openFile(url.path)
        let alreadyOpen = try XCTUnwrap(project.tabs.first)
        XCTAssertTrue(window.reopenLastClosed())
        XCTAssertEqual(project.tabs.map(\.id), [alreadyOpen.id])
        XCTAssertFalse(window.canReopenLastClosed)

        project.close(alreadyOpen)  // File removal and other system callers must not write close history.
        XCTAssertFalse(window.reopenLastClosed())
        XCTAssertEqual(try Data(contentsOf: url), Data("original".utf8))
    }
}

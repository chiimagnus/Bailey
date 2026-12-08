import XCTest
@testable import Bailey

@MainActor
final class ProjectRowReorderTests: XCTestCase {
    private let application = WorkspaceApplication()

    func testProjectRowsPreviewAndCommitTheSameOrder() {
        let owner = application.makeWindow()
        let projects = ["A", "B", "C"].map { Project(customDirectory: "/fixture/" + $0, layout: owner.dockLayout) }
        let ids = projects.map(\.id)
        owner.projects = projects
        owner.selectProject(id: ids[1])
        var drag = fixture(ids)
        drag.update(ids[0], at: CGPoint(x: 40, y: 100), ids: ids)
        let preview = drag.preview(owner.projects).map(\.id)
        XCTAssertEqual(preview, [ids[1], ids[2], ids[0]])
        XCTAssertEqual(drag.offset(ids[0], to: 2), 80)
        XCTAssertEqual(drag.offset(ids[1], to: 0), -40)
        XCTAssertEqual(drag.frames[ids[0]]?.slot, 0, "Preview does not move the hit geometry")
        XCTAssertEqual(owner.makeWindowSnapshot().snapshot.projects.map(\.customDirectory),
                       projects.map(\.customDirectory))

        // Reflow may not have published new row frames at the instant of release.
        let target = drag.finish(ids[0], at: CGPoint(x: 40, y: 100), ids: ids)
        XCTAssertEqual(target, ids[2])
        if let target { XCTAssertTrue(owner.moveProject(ids[0], to: target)) }
        XCTAssertEqual(owner.projects.map(\.id), preview)
        XCTAssertEqual(owner.selectedProjectID, ids[1])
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

    private func fixture(_ ids: [UUID]) -> ProjectRowReorder {
        var drag = ProjectRowReorder()
        for (slot, id) in ids.enumerated() {
            let top = CGFloat(slot * 40)
            drag.frames[id] = .init(slot: slot, top: top, bounds: CGRect(x: 25, y: top, width: 240, height: 38))
        }
        return drag
    }
}

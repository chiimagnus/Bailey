import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class GitScrollFocusTests: XCTestCase {
    private func measurement(_ offset: CGFloat, content: CGFloat = 1000,
                             viewport: CGFloat = 200) -> GitScrollFocus.Measurement {
        .init(offset: offset, contentHeight: content, viewportHeight: viewport)
    }

    @discardableResult
    private func phase(_ state: GitScrollFocus, _ region: GitScrollFocus.Region,
                       _ phase: ScrollPhase, _ offset: CGFloat,
                       content: CGFloat = 1000, viewport: CGFloat = 200,
                       allowed: Bool = true) -> Bool {
        state.phase(region, phase, at: measurement(offset, content: content, viewport: viewport),
                    minimumTravel: 32, canExpand: allowed)
    }

    func testLayoutDoesNotChangeDuringNativeScrollAndMomentum() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            let state = GitScrollFocus()
            phase(state, region, .tracking, 0)
            phase(state, region, .idle, 0)
            XCTAssertNil(state.expanded, "Tracking without actual scrolling must not expand")
            phase(state, region, .interacting, 0)
            phase(state, region, .decelerating, 100)
            XCTAssertNil(state.expanded, "Do not resize a viewport while momentum is active")
            XCTAssertTrue(phase(state, region, .idle, 160))
            XCTAssertEqual(state.expanded, region, "Apply the layout once native scrolling is idle")
            XCTAssertFalse(phase(state, region, .idle, 160))
            phase(state, region, .interacting, 160)
            phase(state, region, .idle, 100)
            XCTAssertEqual(state.expanded, region, "Reverse scrolling must not alter the layout")
        }
    }

    func testPhaseGeometryDetectsCompletedScrollWithoutGeometryCallbacks() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            for (start, end): (CGFloat, CGFloat) in [(0, 90), (800, 700), (100, 200)] {
                let state = GitScrollFocus()
                phase(state, region, .interacting, start)
                XCTAssertNil(state.expanded)
                XCTAssertTrue(phase(state, region, .idle, end))
                XCTAssertEqual(state.expanded, region)
            }
        }
    }

    func testSmallGesturesAccumulateAndPausingPreservesReadingUntilLeaving() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            let state = GitScrollFocus()
            XCTAssertFalse(phase(state, region, .idle, 200))
            phase(state, region, .interacting, 0)
            XCTAssertFalse(phase(state, region, .idle, 15))
            phase(state, region, .interacting, 15)
            XCTAssertTrue(phase(state, region, .idle, 45))
            XCTAssertEqual(state.expanded, region)
            state.pointerInside(false)
            XCTAssertNil(state.expanded)
        }
    }

    func testLeavingDuringMomentumWaitsForIdleAndReentryCancelsRestore() {
        let state = GitScrollFocus()
        phase(state, .graph, .interacting, 0)
        phase(state, .graph, .decelerating, 100)
        state.pointerInside(false)
        XCTAssertNil(state.expanded)
        XCTAssertFalse(phase(state, .graph, .idle, 200))
        phase(state, .graph, .interacting, 200)
        XCTAssertTrue(phase(state, .graph, .idle, 300))
        phase(state, .graph, .interacting, 300)
        phase(state, .graph, .decelerating, 400)
        state.pointerInside(false)
        XCTAssertEqual(state.expanded, .graph)
        state.pointerInside(true)
        phase(state, .graph, .idle, 500)
        XCTAssertEqual(state.expanded, .graph)
        phase(state, .graph, .interacting, 500)
        state.pointerInside(false)
        phase(state, .graph, .idle, 400)
        XCTAssertNil(state.expanded)
    }

    func testNoExpansionForElasticOverscrollResizeShortListsOrBlockedExpansion() {
        for (old, new, allowed) in [
            (measurement(-90), measurement(-10), true),
            (measurement(800), measurement(970), true),
            (measurement(0, content: 210), measurement(10, content: 210), true),
            (measurement(0), measurement(70, viewport: 260), true),
            (measurement(0), measurement(70, content: 1200), true),
            (measurement(0), measurement(200), false),
        ] {
            let state = GitScrollFocus()
            state.phase(.changes, .interacting, at: old, minimumTravel: 32, canExpand: allowed)
            XCTAssertFalse(state.phase(.changes, .idle, at: new, minimumTravel: 32, canExpand: allowed))
            XCTAssertNil(state.expanded)
        }
        let state = GitScrollFocus()
        phase(state, .changes, .interacting, 0)
        phase(state, .changes, .idle, 20)
        phase(state, .graph, .interacting, 0)
        XCTAssertFalse(phase(state, .graph, .idle, 20), "A different scroll area starts its own gesture")
        phase(state, .graph, .interacting, 20)
        XCTAssertTrue(phase(state, .graph, .idle, 60))
        state.reset()
        XCTAssertNil(state.expanded)
    }

    func testProgrammaticScrollAndDisabledPreferenceCancelPendingExpansion() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            let state = GitScrollFocus()
            phase(state, region, .interacting, 0)
            phase(state, region, .animating, 100)
            XCTAssertFalse(phase(state, region, .idle, 200))
            phase(state, region, .interacting, 200)
            XCTAssertFalse(phase(state, region, .idle, 300, allowed: false))
            phase(state, region, .interacting, 300, allowed: false)
            XCTAssertFalse(phase(state, region, .idle, 400, allowed: false))
            XCTAssertNil(state.expanded)
            phase(state, region, .interacting, 400)
            state.reset()
            XCTAssertFalse(phase(state, region, .idle, 500), "A late idle event cannot revive a reset layout")
        }
    }
}

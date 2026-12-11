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

    @discardableResult
    private func geometry(_ state: GitScrollFocus, _ region: GitScrollFocus.Region, _ offset: CGFloat,
                          content: CGFloat = 1000, viewport: CGFloat = 200,
                          allowed: Bool = true) -> Bool {
        state.geometryChanged(region, to: measurement(offset, content: content, viewport: viewport),
                              minimumTravel: 32, canExpand: allowed)
    }

    func testReadingSpaceGrowsContinuouslyBeforeTheNativeGestureEnds() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            let state = GitScrollFocus()
            phase(state, region, .tracking, 0)
            phase(state, region, .idle, 0)
            XCTAssertNil(state.reading)
            phase(state, region, .interacting, 0)
            XCTAssertTrue(geometry(state, region, 40))
            XCTAssertEqual(state.reading?.region, region)
            let first = state.reading?.progress ?? 0
            XCTAssertGreaterThan(first, 0)
            XCTAssertLessThan(first, 1)
            geometry(state, region, 100)
            XCTAssertGreaterThan(state.reading?.progress ?? 0, first)
            let partial = state.reading
            phase(state, region, .idle, 100)
            XCTAssertEqual(state.reading, partial, "Pausing must not snap to full height")
            phase(state, region, .interacting, 100)
            geometry(state, region, 70)
            XCTAssertGreaterThanOrEqual(state.reading?.progress ?? 0, partial?.progress ?? 0)
            phase(state, region, .decelerating, 40)
            phase(state, region, .idle, 0)
            XCTAssertEqual(state.reading?.progress, 1)
        }
    }

    func testPhaseEndpointsCoverLateGeometryCallbacksWithoutCountingTwice() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            for (start, end): (CGFloat, CGFloat) in [(0, 90), (800, 700), (100, 200)] {
                let state = GitScrollFocus()
                phase(state, region, .interacting, start)
                XCTAssertTrue(phase(state, region, .idle, end))
                let partial = state.reading
                XCTAssertEqual(partial?.region, region)
                XCTAssertLessThan(partial?.progress ?? 1, 1)
                XCTAssertFalse(geometry(state, region, end))
                XCTAssertEqual(state.reading, partial)
            }
        }
    }

    func testSmallGesturesAccumulateAndPausingPreservesReadingUntilLeaving() {
        let state = GitScrollFocus()
        phase(state, .changes, .interacting, 0)
        XCTAssertFalse(phase(state, .changes, .idle, 4))
        phase(state, .changes, .interacting, 4)
        XCTAssertTrue(phase(state, .changes, .idle, 20))
        let partial = state.reading
        XCTAssertEqual(partial?.region, .changes)
        XCTAssertLessThan(partial?.progress ?? 1, 1)
        state.pointerInside(false)
        XCTAssertNil(state.reading)
    }

    func testLeavingDuringMomentumWaitsForIdleAndReentryCancelsRestore() {
        let state = GitScrollFocus()
        phase(state, .graph, .interacting, 0)
        phase(state, .graph, .decelerating, 100)
        let reading = state.reading
        XCTAssertEqual(reading?.region, .graph)
        state.pointerInside(false)
        geometry(state, .graph, 150)
        XCTAssertEqual(state.reading, reading)
        state.pointerInside(true)
        geometry(state, .graph, 180)
        XCTAssertGreaterThan(state.reading?.progress ?? 0, reading?.progress ?? 0)
        XCTAssertLessThan(state.reading?.progress ?? 1, 1)
        state.pointerInside(false)
        phase(state, .graph, .idle, 200)
        XCTAssertNil(state.reading)
    }

    func testLayoutAndStatusRefreshDoNotCountAsInputOrEndReading() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            let state = GitScrollFocus()
            phase(state, region, .interacting, 0)
            geometry(state, region, 60)
            let partial = state.reading
            geometry(state, region, 70, viewport: 240)
            geometry(state, region, 50, content: 900, viewport: 240)
            XCTAssertEqual(state.reading, partial)
            phase(state, region, .idle, 50, content: 900, viewport: 240)
            geometry(state, region == .changes ? .graph : .changes, 0, content: 100)
            XCTAssertEqual(state.reading, partial, "Refresh of the peer must not reset the reading session")
            phase(state, region, .interacting, 50, content: 900, viewport: 240)
            geometry(state, region, 220, content: 900, viewport: 240)
            XCTAssertEqual(state.reading?.progress, 1)
        }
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
            XCTAssertNil(state.reading)
        }
    }

    func testDeliberatePeerScrollSwitchesReadingWithoutPassiveGeometryTakingOver() {
        let state = GitScrollFocus()
        phase(state, .changes, .interacting, 0)
        phase(state, .changes, .idle, 50)
        let reading = state.reading
        geometry(state, .graph, 200)
        XCTAssertEqual(state.reading, reading)
        phase(state, .graph, .tracking, 200)
        phase(state, .graph, .idle, 200)
        XCTAssertEqual(state.reading, reading)
        phase(state, .graph, .interacting, 200)
        geometry(state, .graph, 220)
        XCTAssertEqual(state.reading?.region, .changes)
        XCTAssertLessThan(state.reading?.progress ?? 1, reading?.progress ?? 0)
        geometry(state, .graph, 300)
        XCTAssertEqual(state.reading?.region, .graph)
        XCTAssertLessThan(state.reading?.progress ?? 1, 1)
    }

    func testProgrammaticScrollAndDisabledPreferenceCancelPendingExpansion() {
        for region in [GitScrollFocus.Region.changes, .graph] {
            let state = GitScrollFocus()
            phase(state, region, .interacting, 0)
            phase(state, region, .animating, 100)
            XCTAssertFalse(phase(state, region, .idle, 200))
            geometry(state, region, 240)
            phase(state, region, .interacting, 240)
            phase(state, region, .idle, 300, allowed: false)
            XCTAssertNil(state.reading)
            phase(state, region, .interacting, 300)
            state.reset()
            XCTAssertFalse(phase(state, region, .idle, 500))
            XCTAssertNil(state.reading)
        }
    }
}

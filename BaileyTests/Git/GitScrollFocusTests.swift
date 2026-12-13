import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class GitScrollFocusTests: XCTestCase {
    private typealias Region = GitScrollFocus.Region
    private let regions: [Region] = [.changes, .graph]
    private let split = GitScrollFocus.Split(available: 600, baselineChangesHeight: 400,
                                             headerHeight: 22)

    @discardableResult
    private func wheel(_ state: GitScrollFocus, _ region: Region, _ distance: CGFloat,
                       offset: CGFloat = 0, canScrollDown: Bool = true,
                       split: GitScrollFocus.Split? = nil) -> CGFloat {
        state.distribute(distance, in: region, offset: offset,
                         canScrollDown: canScrollDown, split: split ?? self.split)
    }

    func testFoldConsumesInputBeforeContentAndHandsOffTheExactRemainder() {
        for region in regions {
            let state = GitScrollFocus()
            let span = state.layout(in: split).collapseDistance(for: region)
            XCTAssertEqual(wheel(state, region, 40), 0)
            XCTAssertEqual(state.reading?.region, region)
            XCTAssertEqual(state.reading?.progress ?? 0, 40 / span, accuracy: 0.0001)
            let partial = state.layout(in: split)
            XCTAssertEqual(partial.changesVisible, region == .changes ? 440 : 360, accuracy: 0.001)
            XCTAssertEqual(wheel(state, region, span - 40 + 37), 37, accuracy: 0.001)
            XCTAssertEqual(state.reading?.progress, 1)
            XCTAssertEqual(state.layout(in: split).changesVisible,
                           region == .changes ? 600 : 0, accuracy: 0.001,
                           "Both permanent root titles are outside the body-height budget")
            XCTAssertEqual(wheel(state, region, 64, offset: 37), 64)
        }
    }

    func testReverseInsideContentDoesNotMoveTheSplit() {
        for region in regions {
            let state = GitScrollFocus()
            let span = state.layout(in: split).collapseDistance(for: region)
            XCTAssertEqual(wheel(state, region, span + 200), 200)
            let reading = state.reading
            XCTAssertEqual(wheel(state, region, -50, offset: 200), -50)
            XCTAssertEqual(state.reading, reading)
            XCTAssertEqual(wheel(state, region, -150, offset: 150), -150)
            XCTAssertEqual(state.reading, reading, "Exactly reaching the top leaves the split unchanged")
            XCTAssertEqual(wheel(state, region, -30, offset: 0), 0)
            XCTAssertEqual(state.reading?.progress ?? 0, 1 - 30 / span, accuracy: 0.0001)
        }
    }

    func testReverseAcrossTopOnlyUsesSurplusForRestoringLayout() {
        for region in regions {
            let state = GitScrollFocus()
            let span = state.layout(in: split).collapseDistance(for: region)
            XCTAssertEqual(wheel(state, region, span + 120), 120)
            XCTAssertEqual(wheel(state, region, -150, offset: 120), -120)
            XCTAssertEqual(state.reading?.progress ?? 0, 1 - 30 / span, accuracy: 0.0001)
            XCTAssertEqual(wheel(state, region, -(span - 30)), 0, accuracy: 0.0001)
            XCTAssertNil(state.reading)
            XCTAssertEqual(state.layout(in: split).changesVisible, 400)
            XCTAssertEqual(wheel(state, region, -50), -50)
        }
    }

    func testReversalIsContinuousAtEveryPartialProgress() {
        for region in regions {
            for initial: CGFloat in [0.25, 1, 17, 43, 100] {
                let state = GitScrollFocus()
                let original = state.layout(in: split)
                XCTAssertEqual(wheel(state, region, initial), 0, accuracy: 0.0001)
                let partial = state.reading
                XCTAssertEqual(wheel(state, region, -initial / 2), 0, accuracy: 0.0001)
                XCTAssertEqual(state.reading?.progress ?? 0, (partial?.progress ?? 0) / 2, accuracy: 0.0001)
                XCTAssertEqual(wheel(state, region, initial / 2), 0, accuracy: 0.0001)
                XCTAssertEqual(state.reading?.progress ?? 0, partial?.progress ?? 0, accuracy: 0.0001)
                XCTAssertEqual(wheel(state, region, -initial), 0, accuracy: 0.0001)
                XCTAssertNil(state.reading)
                XCTAssertEqual(state.layout(in: split), original)
            }
        }
    }

    func testExistingNonzeroOffsetIsPreservedDuringFold() {
        for region in regions {
            let state = GitScrollFocus()
            XCTAssertEqual(wheel(state, region, 80, offset: 100), 0)
            let partial = state.reading
            XCTAssertEqual(wheel(state, region, -20, offset: 100), -20)
            XCTAssertEqual(state.reading, partial)
            XCTAssertEqual(wheel(state, region, -100, offset: 80), -80)
            XCTAssertLessThan(state.reading?.progress ?? 1, partial?.progress ?? 0)
        }
    }

    func testExplicitPeerSwitchRestoresBeforeFoldingTheNewPeer() {
        for region in regions {
            let state = GitScrollFocus()
            let peer: Region = region == .changes ? .graph : .changes
            XCTAssertEqual(wheel(state, region, 80), 0)
            XCTAssertEqual(wheel(state, peer, 30), 0)
            XCTAssertEqual(state.reading?.region, region)
            let span = state.layout(in: split).collapseDistance(for: region)
            XCTAssertEqual(state.reading?.progress ?? 0, 50 / span, accuracy: 0.0001)
            XCTAssertEqual(wheel(state, peer, 70), 0)
            XCTAssertEqual(state.reading?.region, peer)
            let peerSpan = state.layout(in: split).collapseDistance(for: peer)
            XCTAssertEqual(state.reading?.progress ?? 0, 20 / peerSpan, accuracy: 0.0001)
        }
    }

    func testRefreshAndResizeKeepTheReadingBaselineUntilRestore() {
        for region in regions {
            let state = GitScrollFocus()
            wheel(state, region, 80)
            let reading = state.reading
            let original = state.layout(in: split)
            let refreshed = GitScrollFocus.Split(available: 600, baselineChangesHeight: 54,
                                                  headerHeight: 22)
            XCTAssertEqual(state.layout(in: refreshed), original)
            let resized = GitScrollFocus.Split(available: 900, baselineChangesHeight: 54,
                                                headerHeight: 22)
            XCTAssertEqual(state.layout(in: resized).baselineChangesHeight, 600, accuracy: 0.001)
            XCTAssertEqual(state.reading, reading)
            let generation = state.generation
            state.reset()
            XCTAssertNil(state.reading)
            XCTAssertNotEqual(state.generation, generation)
            XCTAssertEqual(state.layout(in: refreshed).changesVisible, 54)
        }
    }

    func testShortListsUpwardInputAtBaselineAndZeroSpaceStayNative() {
        for region in regions {
            let state = GitScrollFocus()
            XCTAssertEqual(wheel(state, region, 100, canScrollDown: false), 100)
            XCTAssertEqual(wheel(state, region, -100, offset: 150), -100)
            XCTAssertEqual(wheel(state, region, 0), 0)
            let zero = GitScrollFocus.Split(available: 0, baselineChangesHeight: 0, headerHeight: 22)
            XCTAssertEqual(wheel(state, region, 100, split: zero), 100)
            XCTAssertNil(state.reading)
        }
        let state = GitScrollFocus()
        let headerOnly = GitScrollFocus.Split(available: 600, baselineChangesHeight: 0,
                                               headerHeight: 22)
        XCTAssertEqual(wheel(state, .graph, 100, split: headerOnly), 100)
        XCTAssertNil(state.reading)
    }

    func testRootHeadersStayOutsideReadingViewportBudget() {
        for region in regions {
            let state = GitScrollFocus()
            let span = state.layout(in: split).collapseDistance(for: region)
            for fraction: CGFloat in [0, 0.25, 0.5, 0.75, 1] {
                state.reset()
                wheel(state, region, span * fraction)
                let layout = state.layout(in: split)
                let h = split.headerHeight
                XCTAssertNil(layout.region(at: h / 2))
                XCTAssertNil(layout.region(at: h + layout.changesVisible + h / 2))
                XCTAssertNil(layout.region(at: split.available + 2 * h))
                if layout.changesVisible > 0 {
                    XCTAssertEqual(layout.region(at: h + layout.changesVisible / 2), .changes)
                }
                if layout.graphVisible > 0 {
                    XCTAssertEqual(layout.region(at: 2 * h + layout.changesVisible + layout.graphVisible / 2), .graph)
                }
                XCTAssertEqual(layout.changesVisible + layout.graphVisible, split.available, accuracy: 0.001)
            }
        }
    }

    func testNativeClipMovementUsesOnlyAllocatedDistanceAndClampsAtEdges() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 200))
        let document = FlippedDocument(frame: NSRect(x: 0, y: 0, width: 240, height: 1000))
        scroll.documentView = document
        scroll.contentView.scroll(to: .zero)
        XCTAssertEqual(GitScrollWheelView.offset(in: scroll), 0, accuracy: 0.01)
        let state = GitScrollFocus()
        let span = state.layout(in: split).collapseDistance(for: .changes)
        GitScrollWheelView.move(scroll, by: wheel(state, .changes, span + 120))
        XCTAssertEqual(GitScrollWheelView.offset(in: scroll), 120, accuracy: 0.01)
        GitScrollWheelView.move(scroll, by: wheel(state, .changes, -150, offset: 120))
        XCTAssertEqual(GitScrollWheelView.offset(in: scroll), 0, accuracy: 0.01)
        XCTAssertEqual(state.reading?.progress ?? 0, 1 - 30 / span, accuracy: 0.0001)
        GitScrollWheelView.move(scroll, by: 20_000)
        XCTAssertEqual(GitScrollWheelView.offset(in: scroll), 800, accuracy: 1)
        GitScrollWheelView.move(scroll, by: -20_000)
        XCTAssertEqual(GitScrollWheelView.offset(in: scroll), 0, accuracy: 1)
    }

    private final class FlippedDocument: NSView {
        override var isFlipped: Bool { true }
    }
}

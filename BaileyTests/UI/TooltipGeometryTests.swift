import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class TooltipGeometryTests: XCTestCase {
    func testNativeAnchorDoesNotInterceptInputOrAccumulateWhenUpdated() {
        let button = NSButton(frame: CGRect(x: 0, y: 0, width: 100, height: 28))
        let initial = button.subviews.count
        button.setBaileyTooltip("First")
        XCTAssertEqual(button.subviews.count, initial + 1)
        let anchor = button.subviews.last
        XCTAssertNil(anchor?.hitTest(CGPoint(x: 12, y: 12)))
        button.setBaileyTooltip("Updated")
        XCTAssertTrue(button.subviews.last === anchor)
        XCTAssertEqual(button.accessibilityHelp(), "Updated")
        button.setBaileyTooltip(nil)
        XCTAssertEqual(button.subviews.count, initial)
        XCTAssertNil(button.accessibilityHelp())
    }

    func testPreferredEdgeFlipsAndClampsToOwningScreen() {
        let screen = CGRect(x: -1200, y: 80, width: 1200, height: 700)
        let size = CGSize(width: 180, height: 28)
        let topRight = CGRect(x: -22, y: 746, width: 18, height: 24)
        XCTAssertEqual(TooltipGeometry.frame(anchor: topRight, size: size, in: screen,
                                             edge: .above, alignment: .center),
                       CGRect(x: -180, y: 714, width: 180, height: 28))
        let bottomLeft = CGRect(x: -1195, y: 83, width: 30, height: 22)
        XCTAssertEqual(TooltipGeometry.frame(anchor: bottomLeft, size: size, in: screen,
                                             edge: .below, alignment: .trailing),
                       CGRect(x: -1200, y: 109, width: 180, height: 28))
        let center = CGRect(x: -600, y: 380, width: 30, height: 24)
        XCTAssertEqual(TooltipGeometry.frame(anchor: center, size: size, in: screen,
                                             edge: .above, alignment: .center),
                       CGRect(x: -675, y: 408, width: 180, height: 28))
    }
}

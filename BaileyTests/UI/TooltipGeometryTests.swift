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

    func testBubbleUsesInterfaceFontAndIndependentContentSettings() throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        let editor = settings.editorFontSize
        defer { settings.panelFontSize = previous; settings.editorFontSize = editor }
        let shortcuts: [ShortcutBinding?] = [nil, ShortcutBinding(key: "k", modifiers: [.command, .shift])]
        for shortcut in shortcuts {
            func size(_ font: Double) -> CGSize {
                settings.panelFontSize = font
                let host = NSHostingView(rootView: TooltipBubble(text: "Open project", shortcut: shortcut, maxWidth: 600))
                return host.fittingSize
            }
            let normal = size(17)
            let smaller = size(8)
            let larger = size(32)
            XCTAssertLessThan(smaller.height, normal.height)
            XCTAssertGreaterThan(larger.height, normal.height * 1.5)
            XCTAssertGreaterThan(larger.width, normal.width * 1.5)
            settings.editorFontSize = editor == 32 ? 8 : 32
            XCTAssertEqual(size(32), larger)
        }
    }

    func testMountedBubbleUpdatesItsSizeAndLeavesContentFontChangesIndependent() async throws {
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        let editor = settings.editorFontSize
        defer { settings.panelFontSize = original; settings.editorFontSize = editor }
        settings.panelFontSize = 17
        let changed = expectation(description: "Mounted tooltip requests reposition after interface font change")
        var updates = 0
        let host = NSHostingView(rootView: TooltipBubble(text: "Open project", shortcut: .init(key: "k", modifiers: [.command, .shift]), maxWidth: 600, onScaleChange: {
            updates += 1
            changed.fulfill()
        }))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 600, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        let before = host.fittingSize
        settings.editorFontSize = editor == 32 ? 8 : 32
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(host.fittingSize, before)
        settings.panelFontSize = 32
        await fulfillment(of: [changed], timeout: 3)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, before.width)
        XCTAssertGreaterThan(host.fittingSize.height, before.height)
    }

    func testLongUnicodeAndShortcutBubblesFitTheirAvailableWidth() {
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        defer { settings.panelFontSize = original }
        let shortcuts: [ShortcutBinding?] = [nil, .init(key: "k", modifiers: [.control, .option, .shift, .command])]
        let widths: [CGFloat] = [300, 600]
        for font in [8.0, 13, 17, 23, 32] {
            settings.panelFontSize = font
            for width in widths {
                for shortcut in shortcuts {
                    let host = NSHostingView(rootView: TooltipBubble(text: String(repeating: "目录/文件名_λ_🚀\n", count: 30), shortcut: shortcut, maxWidth: width))
                    let size = host.fittingSize
                    XCTAssertGreaterThan(size.height, 0)
                    XCTAssertLessThanOrEqual(size.width, width + 0.5)
                }
            }
        }
    }

    func testLongPathHeightMatchesItsFinalConstrainedWidth() throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        let path = "/Users/chii_magnus/Github/HappyPianist/HappyPianistAVP/Views/Recital/RecitalVolumeStageView.swift"
        for font in [8.0, 17, 32] {
            settings.panelFontSize = font
            for width: CGFloat in [240, 360, 600] {
                let bubble = TooltipBubble(text: path, shortcut: nil, maxWidth: width)
                let controller = NSHostingController(rootView: bubble)
                let size = bubble.measuredSize(in: controller, availableHeight: 2000)
                XCTAssertGreaterThan(size.width, 0)
                XCTAssertLessThanOrEqual(size.width, width)
                let wrapped = controller.sizeThatFits(in: CGSize(width: size.width, height: 2000))
                XCTAssertGreaterThan(wrapped.height, 28 * settings.interfaceChromeScale,
                                     "The actual path wraps at the measured width")
                XCTAssertGreaterThanOrEqual(size.height + 0.5, wrapped.height,
                                            "The panel must fit the wrapped text: font \(font), width \(width), natural \(size), wrapped \(wrapped)")
            }
        }
    }

    func testTallBubblesRespectAvailableHeightWithoutOverlappingAnchor() {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        for font in [8.0, 17, 32] {
            settings.panelFontSize = font
            let screen = CGRect(x: -900, y: 30, width: 320, height: 300)
            let anchor = CGRect(x: -750, y: 170, width: 40, height: 30)
            let available = TooltipGeometry.availableSize(anchor: anchor, in: screen)
            let bubble = TooltipBubble(text: String(repeating: "目录/文件名_λ_🚀\n", count: 30),
                                       shortcut: nil, maxWidth: available.width)
            let controller = NSHostingController(rootView: bubble)
            let size = bubble.measuredSize(in: controller, availableHeight: available.height)
            XCTAssertGreaterThan(size.width, 0)
            XCTAssertGreaterThanOrEqual(size.height, 28 * settings.interfaceChromeScale)
            XCTAssertLessThanOrEqual(size.height, available.height)
            XCTAssertLessThanOrEqual(size.width, available.width)
            let frame = TooltipGeometry.frame(anchor: anchor, size: size, in: screen,
                                              edge: .above, alignment: .leading)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertFalse(frame.intersects(anchor))
            XCTAssertEqual(frame.size, size)
        }
    }

    func testOversizedBubbleStaysInsideVisibleScreen() {
        for screen in [CGRect(x: -900, y: 30, width: 900, height: 500),
                       CGRect(x: 200, y: -700, width: 220, height: 180)] {
            for edge in [TooltipEdge.above, .below] {
                for alignment in [HorizontalAlignment.leading, .center, .trailing] {
                    let frame = TooltipGeometry.frame(anchor: CGRect(x: screen.midX, y: screen.midY, width: 20, height: 20),
                                                      size: CGSize(width: 1000, height: 900), in: screen,
                                                      edge: edge, alignment: alignment)
                    XCTAssertTrue(screen.contains(frame))
                }
            }
        }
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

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
        button.setBaileyTooltip("")
        XCTAssertEqual(button.subviews.count, initial)
        XCTAssertNil(button.accessibilityHelp(), "An empty hint retires its accessibility help")
        button.setBaileyTooltip("Restored")
        XCTAssertEqual(button.subviews.count, initial + 1)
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
                let host = NSHostingView(rootView: TooltipBubble(content: .text("Open project"), shortcut: shortcut))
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
        let bubble = TooltipBubble(content: .text("Open project"), shortcut: .init(key: "k", modifiers: [.command, .shift]), onScaleChange: {
            updates += 1
            changed.fulfill()
        })
        let available = CGSize(width: 600, height: 200)
        let (controller, before) = try XCTUnwrap(bubble.makePanelContent(in: available))
        let window = NSPanel(contentRect: CGRect(origin: CGPoint(x: -2000, y: -2000), size: before),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(before)
        window.orderBack(nil)
        defer { window.contentViewController = nil; window.close() }
        controller.view.layoutSubtreeIfNeeded()
        settings.editorFontSize = editor == 32 ? 8 : 32
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(bubble.makePanelContent(in: available)?.1, before)
        settings.panelFontSize = 32
        await fulfillment(of: [changed], timeout: 3)
        let (_, after) = try XCTUnwrap(bubble.makePanelContent(in: available))
        XCTAssertGreaterThan(after.width, before.width)
        XCTAssertGreaterThan(after.height, before.height)
    }

    func testLongUnicodeAndShortcutBubblesFitTheirAvailableWidth() throws {
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        defer { settings.panelFontSize = original }
        let shortcuts: [ShortcutBinding?] = [nil, .init(key: "k", modifiers: [.control, .option, .shift, .command])]
        let widths: [CGFloat] = [300, 600]
        for font in [8.0, 13, 17, 23, 32] {
            settings.panelFontSize = font
            for width in widths {
                for shortcut in shortcuts {
                    let bubble = TooltipBubble(content: .text(String(repeating: "目录/文件名_λ_🚀\n", count: 30)),
                                               shortcut: shortcut)
                    let (_, size) = try XCTUnwrap(bubble.makePanelContent(in: CGSize(width: width, height: 600)))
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
                let bubble = TooltipBubble(content: .path(path), shortcut: nil)
                let (controller, size) = try XCTUnwrap(bubble.makePanelContent(in: CGSize(width: width, height: 2000)))
                XCTAssertGreaterThan(size.width, 0)
                XCTAssertLessThanOrEqual(size.width, width)
                let host = try XCTUnwrap(controller.children.first as? NSHostingController<TooltipBubble>)
                let wrapped = host.sizeThatFits(in: CGSize(width: size.width, height: 2000))
                XCTAssertEqual(host.view.bounds.size, size)
                XCTAssertGreaterThan(wrapped.height, 28 * settings.interfaceChromeScale,
                                     "The actual path wraps at the measured width")
                XCTAssertGreaterThanOrEqual(size.height + 0.5, wrapped.height,
                                            "The panel must fit the wrapped text: font \(font), width \(width), natural \(size), wrapped \(wrapped)")
            }
        }
    }

    func testPathPresentationPreservesTheOriginalAndHandlesRootAndUnicode() {
        let cases: [(value: String, filename: String?, directory: String?)] = [
            ("README.md", nil, nil),
            ("", nil, nil),
            ("/", nil, nil),
            ("/README.md", "README.md", "/"),
            ("Sources/README.md", "README.md", "Sources"),
            ("/中文/👩🏽‍💻/תיקייה/ファイル.swift", "ファイル.swift", "/中文/👩🏽‍💻/תיקייה"),
            ("/Volumes/\u{0301}draft.swift", "\u{0301}draft.swift", "/Volumes"),
            ("Sources//new\nname.txt", "new\nname.txt", "Sources/"),
            ("/Volumes/Untitled/", nil, nil)
        ]
        for (value, filename, directory) in cases {
            let content = TooltipContent.path(value)
            XCTAssertEqual(content.value, value)
            XCTAssertEqual(content.pathParts?.filename, filename)
            XCTAssertEqual(content.pathParts?.directory, directory)
        }
        XCTAssertNil(TooltipContent.text("/Open/Project").pathParts)
    }

    func testShortHintsShrinkToTheirContentAndRejectImpossiblePanels() throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        settings.panelFontSize = 17
        let bubble = TooltipBubble(content: .text("Open"), shortcut: nil)
        let (_, size) = try XCTUnwrap(bubble.makePanelContent(in: CGSize(width: 600, height: 500)))
        XCTAssertGreaterThan(size.width, 24)
        XCTAssertLessThan(size.width, 80)
        XCTAssertEqual(bubble.makePanelContent(in: CGSize(width: 180, height: 120))?.1, size)
        XCTAssertNil(bubble.makePanelContent(in: CGSize(width: 8, height: 40)))
        XCTAssertNil(bubble.makePanelContent(in: CGSize(width: 600, height: 15)))
    }

    func testDockPathPaintsNextToTheLeadingInsetWithoutAnEmptyGutter() throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        settings.panelFontSize = 17
        let path = "Packages/PianoPerformance/Tests/PianoPerformanceTests/PianoContactGeometryTests.swift"
        let bubble = TooltipBubble(content: .path(path), shortcut: nil)
        let (controller, size) = try XCTUnwrap(bubble.makePanelContent(in: CGSize(width: 360, height: 400)))
        let window = NSPanel(contentRect: CGRect(origin: CGPoint(x: -2200, y: -2200), size: size),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        window.contentViewController = controller
        window.setContentSize(size)
        window.orderBack(nil)
        let view = controller.view
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: image)
        attachment.name = "Dock path tooltip"
        attachment.lifetime = .keepAlways
        add(attachment)
        let columns = (0..<bitmap.pixelsWide).filter { column in
            (0..<bitmap.pixelsHigh).contains { row in
                guard let color = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.deviceRGB) else { return false }
                return color.alphaComponent > 0.9 && min(color.redComponent, color.greenComponent, color.blueComponent) > 0.76
            }
        }
        let firstInk = try XCTUnwrap(columns.first, "The real tooltip must paint visible text")
        let lastInk = try XCTUnwrap(columns.last)
        let pointsPerPixel = size.width / CGFloat(bitmap.pixelsWide)
        XCTAssertLessThanOrEqual(CGFloat(firstInk) * pointsPerPixel, 20, "The path should start at its leading inset")
        XCTAssertLessThanOrEqual(CGFloat(bitmap.pixelsWide - lastInk - 1) * pointsPerPixel, 20,
                                 "The bubble should not reserve an unused trailing gutter")
    }

    func testTallBubblesAreNotCompressedToFitNextToAnAnchor() throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        for font in [8.0, 17, 32] {
            settings.panelFontSize = font
            let screen = CGRect(x: -900, y: 30, width: 320, height: 300)
            let anchor = CGRect(x: -750, y: 170, width: 40, height: 30)
            let available = TooltipGeometry.availableSize(anchor: anchor, in: screen)
            let bubble = TooltipBubble(content: .text(String(repeating: "目录/文件名_λ_🚀\n", count: 30)),
                                       shortcut: nil)
            let (_, natural) = try XCTUnwrap(bubble.makePanelContent(in: CGSize(width: available.width, height: 1000)))
            let limited = bubble.makePanelContent(in: available)?.1
            if natural.height > available.height {
                XCTAssertNil(limited, "Never crop a measured bubble just to make it fit")
            } else {
                XCTAssertEqual(limited, natural)
                let frame = try XCTUnwrap(TooltipGeometry.frame(anchor: anchor, size: natural, in: screen,
                                                                edge: .above, alignment: .leading))
                XCTAssertTrue(screen.insetBy(dx: 8, dy: 8).contains(frame))
                XCTAssertFalse(frame.intersects(anchor))
            }
        }
    }

    func testMountedShortcutsAndPathsStayInsideConstrainedPanel() async throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        let shortcut = ShortcutBinding(key: Character(UnicodeScalar(NSF1FunctionKey + 19)!),
            modifiers: [.control, .option, .shift, .command],
            left: [.control, .shift], right: [.option, .command])
        let message = "中文目录/日本語/👩🏽‍💻/العربية/VeryLongFileName.swift"
        func attribute(_ node: NSObject, _ name: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(name)) else { return nil }
            return node.value(forKey: name)
        }
        func elements(_ node: NSObject) -> [NSObject] {
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return [node] + children.flatMap(elements)
        }
        for (content, binding) in [(TooltipContent.text(message), shortcut as ShortcutBinding?), (.path(message), nil)] {
            for (font, width) in [8.0, 17, 32].flatMap({ font in
                [160, 240, 360, 680].map { (font, CGFloat($0)) }
            }) {
                settings.panelFontSize = font
                let bubble = TooltipBubble(content: content, shortcut: binding)
                let (controller, size) = try XCTUnwrap(bubble.makePanelContent(in: CGSize(width: width, height: 600)))
                XCTAssertGreaterThan(size.width, 0)
                XCTAssertLessThanOrEqual(size.width, width)
                XCTAssertLessThanOrEqual(size.height, 600)
                let window = NSPanel(contentRect: CGRect(origin: CGPoint(x: -2000, y: -2000), size: size),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.contentViewController = nil; window.close() }
                window.contentViewController = controller
                window.setContentSize(size)
                window.orderBack(nil)
                controller.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let pid = ProcessInfo.processInfo.processIdentifier
                _ = await Task.detached {
                    var windows: CFTypeRef?
                    return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                        kAXWindowsAttribute as CFString, &windows).rawValue
                }.value
                controller.view.layoutSubtreeIfNeeded()
                let nodes = (controller.view.accessibilityChildren() as? [NSObject] ?? []).flatMap(elements)
                let expected = (binding?.keycaps ?? []) + [message]
                let bounds = window.convertToScreen(controller.view.convert(controller.view.bounds, to: nil))
                for value in expected {
                    let node = try XCTUnwrap(nodes.first {
                        attribute($0, "accessibilityValue") as? String == value ||
                        attribute($0, "accessibilityLabel") as? String == value
                    }, "Missing mounted text: \(value), \(content), font \(font), width \(width)")
                    let frame = try XCTUnwrap(attribute(node, "accessibilityFrame") as? NSValue).rectValue
                    XCTAssertFalse(frame.isEmpty)
                    XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(frame),
                                  "Clipped \(value): \(frame), panel \(bounds), \(content), font \(font), width \(width)")
                }
            }
        }
    }

    func testHoverOwnershipInvalidatesOnAncestorGeometryScrollAndWindowChanges() throws {
        final class KeyWindow: NSWindow {
            var keyForTest = true
            override var isKeyWindow: Bool { keyForTest }
        }
        let window = KeyWindow(contentRect: CGRect(x: -2000, y: -2000, width: 400, height: 300),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 900))
        scroll.documentView = document
        root.addSubview(scroll)
        let group = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        document.addSubview(group)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let left = TooltipTrackingView(frame: CGRect(x: 10, y: 10, width: 70, height: 30))
        let right = TooltipTrackingView(frame: CGRect(x: 90, y: 10, width: 70, height: 30))
        group.addSubview(left)
        group.addSubview(right)
        left.update(.text("left"), edge: .above, alignment: .leading, shortcut: nil)
        right.update(.text("right"), edge: .above, alignment: .leading, shortcut: nil)
        let presenter = TooltipPresenter.shared
        defer { presenter.dismiss(left); presenter.dismiss(right) }
        func center(_ view: NSView) -> CGPoint {
            view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        XCTAssertNotNil(left.hit(at: center(left)))
        for _ in 0..<100 { left.updateTrackingAreas() }
        XCTAssertEqual(left.trackingAreas.count, 1)
        presenter.hover(left, at: center(left))
        XCTAssertTrue(presenter.anchor === left)
        presenter.hover(right, at: center(right))
        XCTAssertTrue(presenter.anchor === right)
        presenter.dismiss(left)
        presenter.hover(left, at: center(right))
        XCTAssertTrue(presenter.anchor === right, "A delayed exit or off-target hover cannot cancel the new owner")
        group.frame.origin.y += 20
        XCTAssertNil(presenter.anchor, "Moving a parent changes the screen location without changing the anchor frame")
        presenter.hover(left, at: center(left))
        XCTAssertTrue(presenter.anchor === left)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertNil(presenter.anchor)
        presenter.hover(left, at: center(left))
        XCTAssertNil(presenter.anchor, "A clipped anchor cannot schedule a delayed popup")
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        presenter.hover(right, at: center(right))
        XCTAssertTrue(presenter.anchor === right)
        right.removeFromSuperview()
        XCTAssertNil(presenter.anchor)
        group.addSubview(right)
        presenter.hover(right, at: center(right))
        XCTAssertTrue(presenter.anchor === right)
        window.keyForTest = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertNil(presenter.anchor)
        presenter.hover(right, at: center(right))
        XCTAssertNil(presenter.anchor)
        window.keyForTest = true
        presenter.hover(right, at: center(right))
        XCTAssertTrue(presenter.anchor === right)
        right.isHidden = true
        XCTAssertNil(presenter.anchor)
        right.isHidden = false
        presenter.hover(right, at: center(right))
        XCTAssertTrue(presenter.anchor === right)
        window.setContentSize(CGSize(width: 390, height: 290))
        XCTAssertNil(presenter.anchor)
    }

    func testPlacementMatrixPreservesMeasuredSizeAndNeverCoversAnchor() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1280, height: 744),
            CGRect(x: -1920, y: 24, width: 1920, height: 1056),
            CGRect(x: 640, y: -900, width: 640, height: 900),
            CGRect(x: 40, y: 800, width: 220.5, height: 180.5)
        ]
        let fractions: [CGFloat] = [-0.05, 0, 0.1, 0.5, 0.9, 1, 1.05]
        var cases = 0
        for screen in screens {
            let limits = screen.insetBy(dx: 8, dy: 8)
            for x in fractions {
                for y in fractions {
                    let anchor = CGRect(x: screen.minX + screen.width * x - 15,
                                        y: screen.minY + screen.height * y - 12,
                                        width: 30, height: 24)
                    let clipped = anchor.intersection(screen)
                    let above = max(limits.minY, clipped.maxY + 4)
                    let below = min(limits.maxY, clipped.minY - 4)
                    let height = max(limits.maxY - above, below - limits.minY)
                    for size in [CGSize.zero, CGSize(width: 80, height: 21),
                                 CGSize(width: 160, height: 56), CGSize(width: 360, height: 120),
                                 CGSize(width: 600, height: 380), CGSize(width: 1000, height: 900)] {
                        let canFit = !clipped.isEmpty && size.width > 0 && size.height > 0
                            && size.width <= floor(limits.width) && size.height <= floor(height)
                        for edge in [TooltipEdge.above, .below] {
                            for alignment in [HorizontalAlignment.leading, .center, .trailing] {
                                cases += 1
                                let result = TooltipGeometry.frame(anchor: anchor, size: size,
                                                                   in: screen, edge: edge, alignment: alignment)
                                XCTAssertEqual(result != nil, canFit)
                                if let result {
                                    XCTAssertTrue(limits.contains(result))
                                    XCTAssertFalse(result.intersects(clipped))
                                    XCTAssertEqual(result.size, size)
                                    let preferAbove = edge == .above
                                    let preferredFits = preferAbove
                                        ? above + size.height <= limits.maxY
                                        : below - size.height >= limits.minY
                                    if preferredFits {
                                        XCTAssertEqual(preferAbove ? result.minY : result.maxY,
                                                       preferAbove ? above : below,
                                                       accuracy: 0.001)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(cases, 7056)
    }

    func testOversizedBubbleCannotOverlapItsAnchorOrBeClipped() {
        for screen in [CGRect(x: -900, y: 30, width: 900, height: 500),
                       CGRect(x: 200, y: -700, width: 220, height: 180)] {
            for edge in [TooltipEdge.above, .below] {
                for alignment in [HorizontalAlignment.leading, .center, .trailing] {
                    let frame = TooltipGeometry.frame(anchor: CGRect(x: screen.midX, y: screen.midY, width: 20, height: 20),
                                                      size: CGSize(width: 1000, height: 900), in: screen,
                                                      edge: edge, alignment: alignment)
                    XCTAssertNil(frame)
                }
            }
        }
    }

    func testScreenEdgeKeepsAnInsetForTheFloatingBubble() throws {
        let screen = CGRect(x: -1200, y: 80, width: 1200, height: 700)
        let anchor = CGRect(x: -1199, y: 350, width: 20, height: 24)
        let frame = try XCTUnwrap(TooltipGeometry.frame(anchor: anchor, size: CGSize(width: 180, height: 28),
                                                       in: screen, edge: .above, alignment: .leading))
        XCTAssertEqual(frame.minX, screen.minX + 8)
    }

    func testPreferredEdgeFlipsAndClampsToOwningScreen() {
        let screen = CGRect(x: -1200, y: 80, width: 1200, height: 700)
        let size = CGSize(width: 180, height: 28)
        let topRight = CGRect(x: -22, y: 746, width: 18, height: 24)
        XCTAssertEqual(TooltipGeometry.frame(anchor: topRight, size: size, in: screen,
                                             edge: .above, alignment: .center),
                       CGRect(x: -188, y: 714, width: 180, height: 28))
        let bottomLeft = CGRect(x: -1195, y: 83, width: 30, height: 22)
        XCTAssertEqual(TooltipGeometry.frame(anchor: bottomLeft, size: size, in: screen,
                                             edge: .below, alignment: .trailing),
                       CGRect(x: -1192, y: 109, width: 180, height: 28))
        let center = CGRect(x: -600, y: 380, width: 30, height: 24)
        XCTAssertEqual(TooltipGeometry.frame(anchor: center, size: size, in: screen,
                                             edge: .above, alignment: .center),
                       CGRect(x: -675, y: 408, width: 180, height: 28))
    }
}

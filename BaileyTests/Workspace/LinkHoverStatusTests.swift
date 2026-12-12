import AppKit
import XCTest
@testable import Bailey

@MainActor
final class LinkHoverStatusTests: XCTestCase {
    // Host tests check the placement and ownership contract without stealing
    // the user's desktop or moving the physical pointer. UI tests exercise real hover.
    private final class KeyWindow: NSWindow {
        var keyForTest = true
        override var isKeyWindow: Bool { keyForTest }
    }

    func testPlacementAndOwnershipAreLocalToTheVisiblePane() {
        let window = KeyWindow(contentRect: CGRect(x: -2000, y: -2000, width: 400, height: 300),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = container
        let anchor = NSView(frame: container.bounds)
        let first = NSView(frame: container.bounds)
        let second = NSView(frame: container.bounds)
        for view in [anchor, first, second] { container.addSubview(view) }
        let status = LinkHoverStatus()
        status.anchor = anchor

        func windowPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            anchor.convert(CGPoint(x: x, y: y), to: nil)
        }
        XCTAssertNil(status.target)
        status.report("docs/a.md", from: first, at: windowPoint(100, 200))
        XCTAssertEqual(status.target, "docs/a.md")
        XCTAssertFalse(status.trailing)
        XCTAssertEqual(status.availableWidth, 388)

        status.report("https://example.invalid/" + String(repeating: "long", count: 500),
                      from: second, at: windowPoint(20, 10))
        XCTAssertTrue(status.trailing)
        XCTAssertEqual(status.availableWidth, 368)
        status.clear(from: first)
        XCTAssertNotNil(status.target, "A late exit from another link must not clear the current owner")
        status.report("b.md#part", from: second, at: windowPoint(370, 10))
        XCTAssertFalse(status.trailing)
        XCTAssertEqual(status.availableWidth, 358)
        XCTAssertEqual(status.target, "b.md#part")

        status.report("outside", from: second, at: windowPoint(450, 10))
        XCTAssertNil(status.target)
        status.report("hidden", from: first, at: windowPoint(100, 200))
        XCTAssertNotNil(status.target)
        first.isHidden = true
        status.report("hidden", from: first, at: windowPoint(100, 200))
        XCTAssertNil(status.target)
        status.report("current", from: second, at: windowPoint(100, 200))
        XCTAssertEqual(status.target, "current")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertNil(status.target)
        status.report("current", from: second, at: windowPoint(100, 200))
        status.clear(from: second)
        XCTAssertNil(status.target)
    }

    func testClippedSourceAndProgrammaticScrollCannotKeepStaleHover() throws {
        let window = KeyWindow(contentRect: CGRect(x: -2000, y: -2000, width: 400, height: 300),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = container
        let anchor = NSView(frame: container.bounds)
        container.addSubview(anchor)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 1000))
        scroll.documentView = document
        container.addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let status = LinkHoverStatus()
        status.anchor = anchor
        let inside = scroll.contentView.convert(CGPoint(x: 40, y: 40), to: nil)
        let outside = anchor.convert(CGPoint(x: 300, y: 250), to: nil)
        status.report("valid", from: document, at: inside)
        XCTAssertEqual(status.target, "valid")
        status.report("outside source but inside pane", from: document, at: outside)
        XCTAssertNil(status.target, "A delayed native hit must not appear outside the source viewport")

        status.report("before scroll", from: document, at: inside)
        XCTAssertEqual(status.target, "before scroll")
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertNil(status.target, "Programmatic scrolling must invalidate even with no mouse event")

        status.report("before resize", from: document, at: inside)
        XCTAssertEqual(status.target, "before resize")
        window.setContentSize(CGSize(width: 320, height: 260))
        XCTAssertNil(status.target, "Window resizing must clear geometry-dependent hits")
    }

    func testPlacementAtAllSupportedInterfaceScalesAndExtremePaneSizes() {
        let window = KeyWindow(contentRect: CGRect(x: -2000, y: -2000, width: 800, height: 500),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        window.contentView = container
        let anchor = NSView(frame: .zero)
        let source = NSView(frame: .zero)
        container.addSubview(anchor)
        container.addSubview(source)
        let status = LinkHoverStatus()
        status.anchor = anchor
        let long = "https://example.invalid/" + String(repeating: "路径👩‍🚀%23", count: 2000)
        for scale in [0.75, 1, 32.0 / 17] as [CGFloat] {
            status.scale = scale
            for width in [30, 60, 120, 240, 640] as [CGFloat] {
                for height in [20, 40, 80, 300] as [CGFloat] {
                    anchor.frame = CGRect(x: 0, y: 0, width: width, height: height)
                    source.frame = anchor.frame
                    for xFraction in [0.01, 0.25, 0.5, 0.75, 0.99] as [CGFloat] {
                        for yFraction in [0.01, 0.5, 0.99] as [CGFloat] {
                            let point = CGPoint(x: width * xFraction, y: height * yFraction)
                            status.report(long, from: source, at: anchor.convert(point, to: nil))
                            let nearBottom = point.y < 36 * scale
                            let right = nearBottom && point.x < width / 2
                            let horizontalRoom = nearBottom
                                ? (right ? width - point.x : point.x) - 12 * scale
                                : width - 12 * scale
                            let canShow = height >= 36 * scale && horizontalRoom >= 24 * scale
                            XCTAssertEqual(status.target != nil, canShow, "Unexpected result: scale=\(scale), size=\(anchor.bounds.size), point=\(point)")
                            if canShow {
                                XCTAssertEqual(status.target, long)
                                XCTAssertEqual(status.trailing, right)
                                XCTAssertLessThanOrEqual(status.availableWidth + 12 * scale, width + 0.001)
                                XCTAssertLessThanOrEqual(status.availableWidth, horizontalRoom + 0.001)
                            }
                        }
                    }
                }
            }
        }
        status.clear()
    }

    func testChangingOwnersAndAnchorGeometryCannotReuseTheFormerHit() {
        let window = KeyWindow(contentRect: CGRect(x: -2000, y: -2000, width: 600, height: 400),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = container
        let anchor = NSView(frame: container.bounds)
        let left = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        let right = NSView(frame: CGRect(x: 300, y: 0, width: 300, height: 400))
        for child in [anchor, left, right] { container.addSubview(child) }
        let status = LinkHoverStatus()
        status.anchor = anchor
        let leftPoint = left.convert(CGPoint(x: 100, y: 100), to: nil)
        let rightPoint = right.convert(CGPoint(x: 100, y: 100), to: nil)
        status.report("left", from: left, at: leftPoint)
        XCTAssertEqual(status.target, "left")
        status.report("right", from: right, at: rightPoint)
        XCTAssertEqual(status.target, "right")
        left.frame.size.height -= 20
        XCTAssertEqual(status.target, "right", "Observers of the former source must be removed")
        status.report(nil, from: left, at: leftPoint)
        XCTAssertEqual(status.target, "right")
        anchor.frame.size.width -= 20
        XCTAssertNil(status.target)
        status.report("right", from: right, at: rightPoint)
        XCTAssertEqual(status.target, "right")
        status.scale = 1.5
        XCTAssertNil(status.target)
        status.report("right", from: right, at: rightPoint)
        XCTAssertEqual(status.target, "right")
        status.anchor = nil
        XCTAssertNil(status.target)
    }

    func testWindowIsolationAndReparentingRejectDelayedHits() {
        let frame = CGRect(x: -2000, y: -2000, width: 400, height: 300)
        let first = KeyWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let second = KeyWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false
        second.isReleasedWhenClosed = false
        defer { first.close(); second.close() }
        let anchor = NSView(frame: CGRect(origin: .zero, size: frame.size))
        let otherAnchor = NSView(frame: anchor.bounds)
        let source = NSView(frame: anchor.bounds)
        first.contentView = anchor
        second.contentView = otherAnchor
        anchor.addSubview(source)
        let status = LinkHoverStatus()
        status.anchor = anchor
        let point = anchor.convert(CGPoint(x: 100, y: 100), to: nil)

        first.keyForTest = false
        status.report("background", from: source, at: point)
        XCTAssertNil(status.target)
        first.keyForTest = true
        status.report("active", from: source, at: point)
        XCTAssertEqual(status.target, "active")

        first.keyForTest = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: first)
        XCTAssertNil(status.target)
        source.removeFromSuperview()
        otherAnchor.addSubview(source)
        first.keyForTest = true
        status.report("former source", from: source, at: point)
        XCTAssertNil(status.target)
        status.anchor = otherAnchor
        status.report("new owner", from: source, at: otherAnchor.convert(CGPoint(x: 100, y: 100), to: nil))
        XCTAssertEqual(status.target, "new owner")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: first)
        XCTAssertEqual(status.target, "new owner", "The former window must no longer be observed")
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: second)
        XCTAssertNil(status.target)
    }

    func testMarkdownDestinationsPreserveURLSemanticsAndWorkspaceIdentity() throws {
        let context = MarkdownHoverContext()
        let web = try XCTUnwrap(URL(string: "https://example.invalid/a%23b?q=one%20two#part"))
        let relative = try XCTUnwrap(MarkdownNavigation.documentURL("docs/guide%20page.md#heading"))
        let anchor = try XCTUnwrap(MarkdownNavigation.documentURL("#heading"))
        XCTAssertEqual(context.destination(web), web.absoluteString)
        XCTAssertEqual(context.destination(relative), relative.absoluteString)
        XCTAssertEqual(context.destination(anchor), "#heading")
        XCTAssertNil(context.destination(try XCTUnwrap(URL(string: "javascript:void(0)"))))
        for raw in ["mailto:person@example.invalid", "https://example.invalid/路径?x=one%20two#片段",
                    "docs/guide.md:17:4", "../中文目录/文件%23名.md", "./a%25b.md"] {
            let target = try XCTUnwrap(MarkdownNavigation.documentURL(raw))
            XCTAssertEqual(context.destination(target), target.absoluteString, raw)
        }
        for raw in ["ftp://example.invalid/file", "data:text/plain,hello", "//example.invalid/path", "file:///tmp/private.md"] {
            XCTAssertNil(context.destination(try XCTUnwrap(MarkdownNavigation.documentURL(raw))), raw)
        }

        let remote = MarkdownHoverContext(workspace: "ssh:windows")
        XCTAssertEqual(remote.destination(relative), "ssh:windows: " + relative.absoluteString)
        XCTAssertEqual(remote.destination(web), web.absoluteString)
        XCTAssertEqual(remote.destination(anchor), "#heading")
        let historical = MarkdownHoverContext(crossDocument: false)
        XCTAssertNil(historical.destination(web))
        XCTAssertNil(historical.destination(relative))
        XCTAssertEqual(historical.destination(anchor), "#heading")
        XCTAssertNil(MarkdownHoverContext(current: false).destination(anchor))
    }
}

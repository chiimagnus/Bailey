import Accessibility
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Bailey

@MainActor
final class PreviewScrollViewTests: XCTestCase {
    func testInvalidSVGEditsRetainVisiblePixelsAndViewportAcrossRemount() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appending(path: "Live.svg")
        func source(_ color: String) -> String {
            """
            <svg xmlns="http://www.w3.org/2000/svg" width="1200" height="900" viewBox="0 0 1200 900">
              <rect x="0" y="0" width="1200" height="900" fill="#f9faff"/>
              <path d="M 100 100 H 1100 V 800 H 100 Z" fill="\(color)"/>
              <path d="M 200 200 L 1000 700" fill="none" stroke="#303030" stroke-width="3"/>
            </svg>
            """
        }
        let original = Data(source("#ff0000").utf8)
        try original.write(to: path)
        let raster = NSBitmapImageRep(cgImage: try SVGArtwork.render(original).image)
        let expectedRed = try XCTUnwrap(raster.colorAt(x: raster.pixelsWide / 3, y: raster.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(expectedRed.redComponent * expectedRed.alphaComponent, 0.8)
        XCTAssertGreaterThan(expectedRed.redComponent - expectedRed.greenComponent, 0.4)
        let project = Project(customDirectory: "/fixture/Live SVG", layout: .init())
        project.openLocalFile(path.path)
        let pane = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = pane.content else { return XCTFail("Expected SVG tab") }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 440, height: 340),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer { project.terminateAll(); window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(CGSize(width: 440, height: 340))
        window.orderFront(nil)
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)

        func replace(_ text: String) {
            file.nativeTextStorage.replaceCharacters(
                in: NSRange(location: 0, length: file.nativeTextStorage.length), with: text
            )
        }
        func paints(_ isColor: (NSColor) -> Bool) -> Bool {
            autoreleasepool {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                guard let scroll = previewScroll(in: host),
                      scroll.bounds.width > 0, scroll.bounds.height > 0,
                      let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { return false }
                scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
                for y in stride(from: bitmap.pixelsHigh / 4, to: bitmap.pixelsHigh * 3 / 4, by: 8) {
                    for x in stride(from: bitmap.pixelsWide / 4, to: bitmap.pixelsWide * 3 / 4, by: 8) {
                        if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                           color.alphaComponent > 0.95, isColor(color) { return true }
                    }
                }
                return false
            }
        }
        func red() -> Bool { paints { $0.redComponent > 0.8 && $0.redComponent - $0.greenComponent > 0.4 && $0.redComponent - $0.blueComponent > 0.4 } }
        func green() -> Bool { paints { $0.greenComponent > 0.8 && $0.greenComponent - $0.redComponent > 0.4 && $0.greenComponent - $0.blueComponent > 0.4 } }
        // The floating surface uses system material, whose composited color is
        // not stable across window activation. Inspect the actual mounted text
        // and source action; the canvas pixels are verified separately above.
        func attribute(_ node: NSObject, _ key: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(key)) else { return nil }
            return node.value(forKey: key)
        }
        func descendants(_ node: NSObject) -> [NSObject] {
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return [node] + children.flatMap(descendants)
        }
        func visibleBannerElements() -> [NSObject] {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bounds = host.convert(host.bounds, to: nil)
            return (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(descendants).filter {
                guard let frame = (attribute($0, "accessibilityFrame") as? NSValue)?.rectValue else { return false }
                let local = window.convertFromScreen(frame)
                return !local.isEmpty && bounds.contains(local)
            }
        }
        func hasStaleBanner() -> Bool {
            let title = String(localized: "SVG preview not updated.", table: "Editor")
            return visibleBannerElements().contains {
                attribute($0, "accessibilityLabel") as? String == title
                    || attribute($0, "accessibilityValue") as? String == title
            }
        }
        func hasStaleError() -> Bool {
            guard let error = file.svgPreview?.error else { return false }
            let nodes = visibleBannerElements()
            return nodes.contains {
                attribute($0, "accessibilityLabel") as? String == error
                    || attribute($0, "accessibilityValue") as? String == error
            } && nodes.contains {
                attribute($0, "accessibilityIdentifier") as? String == "bailey.svg.showSource"
            }
        }

        try await waitFor("Mount the original SVG canvas") {
            host.layoutSubtreeIfNeeded()
            return previewScroll(in: host)?.documentView?.subviews.first?.frame.size == CGSize(width: 1200, height: 900)
        }
        let initial = try XCTUnwrap(previewScroll(in: host))
        initial.layoutSubtreeIfNeeded()
        try await waitFor("Paint the original red SVG at fit") { red() }
        initial.setZoom(3, at: CGPoint(x: 600, y: 450))
        initial.contentView.scroll(to: CGPoint(x: 380, y: 260))
        initial.reflectScrolledClipView(initial.contentView)
        try await waitFor("Paint the original red SVG") { red() }
        let position = try XCTUnwrap(file.graphicViewportPosition)
        XCTAssertFalse(hasStaleBanner())
        let invalid = "<svg><g></svg>"
        XCTAssertThrowsError(try SVGArtwork.parse(Data(invalid.utf8)))
        replace(invalid)
        try await waitFor("An invalid document must report the parse error") {
            file.svgPreview?.request == file.textPreviewRequestID && file.svgPreview?.error != nil
        }
        XCTAssertTrue(previewScroll(in: host) === initial, "Invalid XML must not remove the last valid native canvas")
        XCTAssertTrue(red(), "The last valid pixels must stay visible, rather than an empty preview")
        try await waitFor("Show the stale title, parse error and source action") { hasStaleBanner() && hasStaleError() }
        XCTAssertEqual(file.text, invalid)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), original)

        // Switching to source and remounting while the document is invalid
        // must preserve the same file's last valid artwork and reading anchor.
        file.setFilePreview(false)
        try await waitFor("Detach the drawing when switching to source") { previewScroll(in: host) == nil }
        file.setFilePreview(true)
        try await waitFor("Remount the last valid red drawing") { red() }
        let remounted = try XCTUnwrap(previewScroll(in: host))
        XCTAssertEqual(remounted.pixelScale, position.pixelScale, accuracy: 0.001)
        XCTAssertEqual(remounted.contentView.bounds.midX, position.center.x, accuracy: 2)
        XCTAssertEqual(remounted.contentView.bounds.midY, position.center.y, accuracy: 2)
        XCTAssertNotNil(file.svgPreview?.error)
        try await waitFor("The remounted canvas visibly labels its last valid drawing as stale") {
            hasStaleBanner() && hasStaleError()
        }


        for _ in 0..<100 { replace(invalid) }
        let latest = source("#00ff00")
        replace(latest)
        // Move the actual native clip view while the new drawing is pending.
        XCTAssertNotEqual(file.svgPreview?.drawing?.request, file.textPreviewRequestID)
        let origin = remounted.contentView.bounds.origin
        remounted.contentView.scroll(to: CGPoint(x: origin.x + 45, y: origin.y + 35))
        remounted.reflectScrolledClipView(remounted.contentView)
        let moved = try XCTUnwrap(file.graphicViewportPosition)
        XCTAssertGreaterThan(abs(moved.center.x - position.center.x), 10)
        XCTAssertGreaterThan(abs(moved.center.y - position.center.y), 10)
        try await waitFor("Only the newest valid green drawing may replace the previous pixels") { green() }
        let updated = try XCTUnwrap(previewScroll(in: host))
        XCTAssertTrue(updated === remounted)
        XCTAssertEqual(updated.pixelScale, moved.pixelScale, accuracy: 0.001)
        XCTAssertEqual(updated.contentView.bounds.midX, moved.center.x, accuracy: 2)
        XCTAssertEqual(updated.contentView.bounds.midY, moved.center.y, accuracy: 2)
        XCTAssertNil(file.svgPreview?.error)
        try await waitFor("Remove the stale banner after a valid edit") { !hasStaleBanner() }
        XCTAssertEqual(file.text, latest)
        XCTAssertEqual(try Data(contentsOf: path), original)
        // Exercise retirement without invoking the separate dirty-close/save policy.
        file.retireContent()
        try await waitFor("Closing the file must detach the native drawing") { previewScroll(in: host) == nil }
        XCTAssertTrue(updated.documentView?.subviews.isEmpty == true)
    }

    func testMountedSVGUsesTheNewestEditAndReleasesCanvasesOnRenameAndClose() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appending(path: "Diagram.svg")
        let renamed = root.appending(path: "Diagram.txt")
        func svg(width: Int, fill: String, shapes: String = "") -> String {
            """
            <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="48">
              \(shapes)<rect width="\(width)" height="48" fill="\(fill)"/>
            </svg>
            """
        }
        let original = Data(svg(width: 64, fill: "#ff0000").utf8)
        try original.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { file.retireContent(); window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
        window.contentView = host
        window.orderFront(nil)
        func waitForCanvas(width: Int) async throws -> SVGPreviewScrollView {
            try await waitFor("Mount the document with width \(width) in the native SVG canvas") {
                let size = previewScroll(in: host)?.documentView?.subviews.first?.frame.size
                return size == CGSize(width: width, height: 48)
            }
            return try XCTUnwrap(previewScroll(in: host) as? SVGPreviewScrollView)
        }
        func replaceSource(with text: String) {
            file.nativeTextStorage.replaceCharacters(
                in: NSRange(location: 0, length: file.nativeTextStorage.length), with: text
            )
        }

        let initialCanvas = try await waitForCanvas(width: 64)
        let originalRequest = file.textPreviewRequestID
        let manyShapes = String(repeating: "<circle cx=\"1\" cy=\"1\" r=\"1\"/>", count: 4094)
        replaceSource(with: svg(width: 80, fill: "#0000ff", shapes: manyShapes))
        try await Task.sleep(for: .milliseconds(15))
        replaceSource(with: "<svg><g>")
        await Task.yield()
        let latest = svg(width: 96, fill: "#00ff00")
        replaceSource(with: latest)
        let latestCanvas = try await waitForCanvas(width: 96)
        XCTAssertNotEqual(file.textPreviewRequestID, originalRequest)
        XCTAssertEqual(file.text, latest)
        XCTAssertTrue(file.isDirty)
        if initialCanvas !== latestCanvas { XCTAssertTrue(initialCanvas.documentView?.subviews.isEmpty == true) }

        try FileManager.default.moveItem(at: path, to: renamed)
        file.updatePath(renamed.path)
        try await waitFor("Renaming to .txt must detach the SVG view") { previewScroll(in: host) == nil }
        XCTAssertTrue(latestCanvas.documentView?.subviews.isEmpty == true)
        XCTAssertEqual(file.text, latest)
        XCTAssertEqual(try Data(contentsOf: renamed), original)

        try FileManager.default.moveItem(at: renamed, to: path)
        file.updatePath(path.path)
        let restored = try await waitForCanvas(width: 96)
        file.retireContent()
        try await waitFor("Closing the file must remove the preview") { previewScroll(in: host) == nil }
        XCTAssertTrue(restored.documentView?.subviews.isEmpty == true)
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testFileGIFAdvancesPast32FramesAndPausesWithoutRefitting() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Long.gif")
        let bytes = try makeLongGIF()
        try bytes.write(to: url)
        let source = try XCTUnwrap(RasterPreview.source(bytes))
        XCTAssertEqual(RasterPreview.gifFrameCount(source), 34)
        let last = try RasterPreview.gifFrame(source, at: 33, maximumDimension: 24)
        XCTAssertTrue(isGreen(NSBitmapImageRep(cgImage: last.image)))
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let viewport = CGRect(x: 0, y: 0, width: 400, height: 320)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); file.retireContent() }
        let host = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
        window.contentView = host
        window.orderFront(nil)
        let scroll = try await startGIF(in: host, file: file)
        let pauseTitle = String(localized: "Pause Animation", table: "Editor")
        let resumeTitle = String(localized: "Resume Animation", table: "Editor")
        let item = try XCTUnwrap(scroll.menu?.item(withTitle: pauseTitle))
        scroll.zoomIn()
        let scale = scroll.pixelScale
        try await waitFor("Start playback") {
            file.gifPlayback?.image != nil || file.gifPlayback?.failed == true
        }
        XCTAssertFalse(file.gifPlayback?.failed == true)
        try await waitFor("Select the final green frame") {
            file.gifPlayback?.image.map { isGreen(NSBitmapImageRep(cgImage: $0)) } == true
        }
        try await waitFor("Draw the final green frame") { isGreen(scroll) }
        XCTAssertEqual(scroll.pixelScale, scale, accuracy: 0.001)
        let actions = try XCTUnwrap(scroll.accessibilityCustomActions())
        XCTAssertEqual(actions.map(\.name), scroll.menu?.items.map(\.title))
        let accessiblePause = try XCTUnwrap(actions.first { $0.name == pauseTitle }?.handler)
        XCTAssertTrue(accessiblePause())
        try await waitFor { scroll.menu?.item(withTitle: resumeTitle) != nil }
        XCTAssertEqual(scroll.accessibilityCustomActions()?.map(\.name), scroll.menu?.items.map(\.title))
        XCTAssertFalse(accessiblePause(), "An old pause action must not resume playback")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(isGreen(scroll))
        let resume = try XCTUnwrap(scroll.menu?.item(withTitle: resumeTitle))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(resume.action), to: resume.target, from: resume))
        try await waitFor("Resume animation") { !isGreen(scroll) }
        XCTAssertEqual(scroll.pixelScale, scale, accuracy: 0.001)

        try await waitFor("Loop back to the last frame") { isGreen(scroll) }
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        let playback = try XCTUnwrap(file.gifPlayback)
        let remounted = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
        window.contentView = remounted
        try await waitFor("Remount a paused animation") {
            previewScroll(in: remounted)?.menu?.item(withTitle: resumeTitle) != nil
        }
        let remountedScroll = try XCTUnwrap(previewScroll(in: remounted))
        XCTAssertTrue(file.gifPlayback === playback)
        XCTAssertTrue(isGreen(remountedScroll))
        let resumeActions = try XCTUnwrap(remountedScroll.accessibilityCustomActions())
        XCTAssertEqual(resumeActions.map(\.name), remountedScroll.menu?.items.map(\.title))
        let accessibleResume = try XCTUnwrap(resumeActions.first { $0.name == resumeTitle }?.handler)
        XCTAssertTrue(accessibleResume())
        try await waitFor("Resume through the remounted accessibility action") { !isGreen(remountedScroll) }
        XCTAssertEqual(remountedScroll.pixelScale, scale, accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        file.retireContent()
        try await waitFor("Remove the native image viewer after a true close") { previewScroll(in: remounted) == nil }
        let retired = try XCTUnwrap(renderedBitmap(remountedScroll))
        let center = try XCTUnwrap(retired.colorAt(x: retired.pixelsWide / 2, y: retired.pixelsHigh / 2))
        XCTAssertEqual(center.alphaComponent, 0, accuracy: 0.01, "A cached native view must release its image on dismantle")
        XCTAssertNil(remountedScroll.menu?.item(withTitle: resumeTitle))
        XCTAssertEqual(remountedScroll.accessibilityCustomActions()?.map(\.name), remountedScroll.menu?.items.map(\.title))
        XCTAssertFalse(accessibleResume(), "A retired animation action must not resume a closed file")
    }

    func testMarkdownInspectorUsesOriginalGeometryAndNativeVectorViewport() async throws {
        let originalSize = CGSize(width: 3072, height: 128)
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            bytes, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, try solidRaster(size: originalSize, color: .green), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let raster = try MarkdownPicture.decode(bytes as Data)
        XCTAssertLessThan(raster.poster.width, Int(originalSize.width))
        let detail = try await raster.originalRaster()
        XCTAssertEqual(detail.bounds.size, originalSize)
        let region = CGRect(x: 2800, y: 40, width: 32, height: 32)
        let patch = try await detail.render(region)
        XCTAssertEqual(patch.rect, region)
        XCTAssertEqual(patch.image.width, 32)
        XCTAssertEqual(patch.image.height, 32)
        XCTAssertTrue(isGreen(NSBitmapImageRep(cgImage: patch.image)))
        let vectorSize = CGSize(width: 80, height: 40)
        let svg = try MarkdownPicture.decode(Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
                <rect width="80" height="40" fill="#00ff00"/>
            </svg>
            """.utf8))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 480, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for (picture, size, vector) in [(raster, originalSize, false), (svg, vectorSize, true)] {
            let started = ContinuousClock.now
            let host = NSHostingView(rootView: MarkdownPictureInspector(picture: picture))
            host.sizingOptions = []
            window.contentView = host
            window.setContentSize(CGSize(width: 480, height: 360))
            window.orderBack(nil)
            try await waitFor { previewScroll(in: host) != nil }
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(previewScroll(in: host))
            XCTAssertEqual(scroll.documentView?.frame.size, size)
            XCTAssertEqual(scroll.isScalableVector, vector)
            if vector {
                try await waitFor("Markdown inspector must display the actual SVG pixels") {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    guard let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { return false }
                    scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
                    return self.samplesPrimaryColors(bitmap).green
                }
                print("SVG_MARKDOWN_INSPECTOR|firstPixels=\(started.duration(to: .now))")
            }
            window.contentView = nil
        }
    }

    func testOneHundredTinyAndOrdinaryInlineSVGsPaintWithoutNativeViewportWorkers() async throws {
        func picture(_ width: Int, _ height: Int, _ color: String) async throws -> MarkdownPicture {
            let data = Data("""
                <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)">
                  <rect width="\(width)" height="\(height)" fill="\(color)"/>
                </svg>
                """.utf8)
            return try await Task.detached { try MarkdownPicture.decode(data) }.value
        }
        let started = ContinuousClock.now
        let tiny = try await picture(1, 2, "#ff0000")
        let ordinary = try await picture(80, 40, "#00ff00")
        let view = LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 2), count: 10), spacing: 2) {
            ForEach(0..<100) { index in
                MarkdownNativeImage(picture: index.isMultiple(of: 2) ? tiny : ordinary,
                                    alt: "Figure \(index)", url: nil, width: 20, height: 16)
                    .frame(width: 22, height: 17)
            }
        }.frame(width: 250, height: 200)
        let window = NSWindow(contentRect: CGRect(x: -1800, y: -1800, width: 250, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(CGSize(width: 250, height: 200))
        window.orderBack(nil)
        try await waitFor("Tiny red and ordinary green SVG posters must visibly paint inline") {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let colors = samplesPrimaryColors(bitmap)
            return colors.red && colors.green
        }
        XCTAssertNil(previewScroll(in: host), "Inline posters must not each mount an interactive SVG worker")
        print("SVG_INLINE_POSTERS|count=100|firstBoth=\(started.duration(to: .now))")
    }

    func testInlineGIFFollowsTheSystemAnimationPreferenceAndPausesWhenInactive() async throws {
        let picture = try MarkdownPicture.decode(makeLongGIF(count: 2))
        XCTAssertNotNil(picture.animation)
        let bounds = NSRect(x: 0, y: 0, width: 96, height: 96)
        func view(active: Bool) -> some View {
            MarkdownNativeImage(picture: picture, alt: "Two frame GIF", url: nil, width: 96, height: 96)
                .frame(width: bounds.width, height: bounds.height)
                .environment(\.appearsActive, active)
        }
        let window = NSWindow(contentRect: bounds.offsetBy(dx: -2000, dy: -2000),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view(active: false))
        host.sizingOptions = []
        let container = NSView(frame: bounds)
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.contentView = container
        window.setContentSize(bounds.size)
        window.orderFront(nil)

        func centerColor() -> NSColor? {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
        }
        func red() -> Bool {
            guard let color = centerColor() else { return false }
            return color.alphaComponent > 0.9 && color.redComponent > 0.7
                && color.redComponent - color.greenComponent > 0.35
                && color.redComponent - color.blueComponent > 0.35
        }
        func green() -> Bool {
            guard let color = centerColor() else { return false }
            return color.alphaComponent > 0.9 && color.greenComponent > 0.7
                && color.greenComponent - color.redComponent > 0.35
                && color.greenComponent - color.blueComponent > 0.35
        }
        XCTAssertEqual(host.bounds.width, bounds.width, accuracy: 1)
        XCTAssertEqual(host.bounds.height, bounds.height, accuracy: 1)
        try await waitFor("Inactive Markdown GIF displays its first actual frame") { red() }
        host.rootView = view(active: true)
        if AccessibilitySettings.animatedImagesEnabled {
            try await waitFor("System permits animation of the inline GIF") { green() }
            host.rootView = view(active: false)
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(75))
                XCTAssertTrue(green(), "Inactive inline animation must keep its current pixels")
            }
            host.rootView = view(active: true)
            try await waitFor("Inline GIF resumes after becoming active") { red() }
        } else {
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(75))
                XCTAssertTrue(red(), "System disables automatic animation")
            }
        }
    }

    func testSustainedRealGIFPlaybackRetiresItsNativeFrames() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BAILEY_IMAGE_LONG_SESSION"] == "1",
              let root = environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_LONG_SESSION=1 and BAILEY_IMAGE_ACCEPTANCE_ROOT")
        }
        let source = URL(fileURLWithPath: root).appending(path: "images/动画-34帧.gif")
        let bytes = try Data(contentsOf: source)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Sustained.gif")
        try bytes.write(to: url)
        let project = Project(customDirectory: directory.path, layout: .init())
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { project.terminateAll(); window.close() }
        project.openLocalFile(url.path)
        let pane = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = pane.content else { return XCTFail("Expected a file tab") }
        let before = rasterMemory()
        let cpuStart = cpuSeconds()
        let started = ContinuousClock.now
        weak var lastFrame: CGImage?
        let cycle = try await { @MainActor () async throws -> (firstPixels: Duration, frames: Int,
                                                              positions: Int, samples: [Double]) in
            let firstHost = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
            window.contentView = firstHost
            window.orderFront(nil)
            let firstScroll = try await startGIF(in: firstHost, file: file)
            let firstPixels = started.duration(to: .now)
            let playback = try XCTUnwrap(file.gifPlayback)
            firstScroll.zoomIn()
            let scale = firstScroll.pixelScale
            var residentSamples: [Double] = []
            @MainActor func observedSprite(_ scroll: PreviewScrollView) -> Int? {
                guard let strip = renderedBitmap(scroll, region: CGRect(x: 0, y: 101, width: 320, height: 1)) else {
                    return nil
                }
                let blue = stride(from: 20, to: 300, by: 2).filter { column in
                    guard let color = strip.colorAt(x: column, y: 0)?.usingColorSpace(.sRGB) else { return false }
                    return color.blueComponent > 0.69 && color.greenComponent < 0.54
                }
                guard let first = blue.first, let last = blue.last, last - first >= 10 else { return nil }
                return (first + last) / 2
            }
            @MainActor func observe(_ scroll: PreviewScrollView,
                                    forSeconds seconds: Int) async throws -> (frames: Int, positions: Int) {
                let start = ContinuousClock.now
                let end = start.advanced(by: .seconds(seconds))
                var nextPixels = start
                var nextMemory = start
                var prior: CGImage?
                var frames = 0
                var positions: Set<Int> = []
                while ContinuousClock.now < end {
                    guard !playback.failed else { throw CocoaError(.fileReadCorruptFile) }
                    if let current = playback.image, current !== prior {
                        frames += 1
                        prior = current
                    }
                    let now = ContinuousClock.now
                    if now >= nextPixels {
                        if let center = observedSprite(scroll) { positions.insert(center) }
                        nextPixels = now.advanced(by: .milliseconds(400))
                    }
                    if now >= nextMemory {
                        residentSamples.append(residentMiB())
                        nextMemory = now.advanced(by: .seconds(5))
                    }
                    try await Task.sleep(for: .milliseconds(35))
                }
                XCTAssertGreaterThan(frames, seconds * 7, "Playback must sustain the real 120 ms frames")
                XCTAssertGreaterThan(positions.count, 6, "Native pixels must show the moving sprite")
                XCTAssertEqual(scroll.pixelScale, scale, accuracy: 0.001)
                return (frames, positions.count)
            }

            let first = try await observe(firstScroll, forSeconds: 90)
            let pauseTitle = String(localized: "Pause Animation", table: "Editor")
            let resumeTitle = String(localized: "Resume Animation", table: "Editor")
            let pause = try XCTUnwrap(firstScroll.menu?.item(withTitle: pauseTitle))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pause.action), to: pause.target, from: pause))
            let replacement = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
            do {
                let pausedFrame = try XCTUnwrap(playback.image)
                window.contentView = replacement
                try await waitFor("Remount the same paused frame") {
                    previewScroll(in: replacement)?.menu?.item(withTitle: resumeTitle) != nil
                }
                try await Task.sleep(for: .milliseconds(650))
                XCTAssertTrue(file.gifPlayback === playback)
                XCTAssertTrue(playback.isPaused(automaticallyPlays: true))
                XCTAssertTrue(playback.image === pausedFrame)
            }
            let nextScroll = try XCTUnwrap(previewScroll(in: replacement))
            let resume = try XCTUnwrap(nextScroll.menu?.item(withTitle: resumeTitle))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(resume.action), to: resume.target, from: resume))
            let second = try await observe(nextScroll, forSeconds: 30)
            lastFrame = playback.image
            project.close(pane)
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertNil(file.gifPlayback)
            XCTAssertNil(playback.image)
            try await waitFor("Closing must dismantle the real canvas") { previewScroll(in: replacement) == nil }
            let retired = try XCTUnwrap(renderedBitmap(nextScroll, region: CGRect(x: 159, y: 95, width: 1, height: 1)))
            XCTAssertEqual(try XCTUnwrap(retired.colorAt(x: 0, y: 0)).alphaComponent, 0, accuracy: 0.01)
            XCTAssertNil(nextScroll.menu?.item(withTitle: pauseTitle))
            window.contentView = nil
            return (firstPixels, first.frames + second.frames, first.positions + second.positions, residentSamples)
        }()
        try await waitFor("Closing must release the last decoded pixels") { lastFrame == nil }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [url.lastPathComponent])
        let after = rasterMemory()
        print("GIF_SUSTAINED elapsed=\(started.duration(to: .now)) cpu_s=\(cpuSeconds() - cpuStart) first_pixels=\(cycle.firstPixels) frames=\(cycle.frames) drawn_positions=\(cycle.positions) rss_before=\(before) rss_after_close=\(after) samples=\(cycle.samples)")
        let warmed = try XCTUnwrap(cycle.samples.prefix(6).max())
        let late = try XCTUnwrap(cycle.samples.suffix(6).max())
        XCTAssertLessThan(late - warmed, 48, "Sustained playback must not retain each published frame")
    }

    func testNativeGIFsAtTheAttainableInlinePixelAndFrameBoundaries() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixtures = [
            (width: 999, height: 286, frames: 28, pixels: 7_999_992, animated: true),
            (width: 1_000, height: 1_000, frames: 8, pixels: 8_000_000, animated: true),
            (width: 863, height: 927, frames: 10, pixels: 8_000_010, animated: false),
            (width: 24, height: 24, frames: 32, pixels: 18_432, animated: true),
            (width: 24, height: 24, frames: 33, pixels: 19_008, animated: false),
        ]
        for fixture in fixtures {
            let bytes = try makeLongGIF(width: fixture.width, height: fixture.height, count: fixture.frames)
            let native = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetCount(native), fixture.frames)
            let preview = try MarkdownPicture.decode(bytes)
            XCTAssertEqual(preview.poster.width, fixture.width)
            XCTAssertEqual(preview.poster.height, fixture.height)
            XCTAssertFalse(isGreen(NSBitmapImageRep(cgImage: preview.poster)))
            if fixture.animated {
                let prepared = try await XCTUnwrap(preview.animation).prepare()
                XCTAssertEqual(prepared.count, fixture.frames)
                var pixels = 0
                for index in 0..<prepared.count {
                    let frame = try await prepared.read(index)
                    pixels += frame.image.width * frame.image.height
                }
                XCTAssertEqual(pixels, fixture.pixels)
                let last = try await prepared.read(prepared.count - 1)
                XCTAssertTrue(isGreen(NSBitmapImageRep(cgImage: last.image)))
            } else {
                XCTAssertNil(preview.animation)
            }

            let url = folder.appending(path: "\(fixture.pixels).gif")
            try bytes.write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            try await waitFor { file.gifFramesRequest() != nil }
            let request = try XCTUnwrap(file.gifFramesRequest())
            let source = try await request()
            XCTAssertEqual(source.count, fixture.frames)
            let last = try await source.read(source.count - 1)
            XCTAssertEqual(last.image.width * last.image.height * source.count, fixture.pixels)
            XCTAssertTrue(isGreen(NSBitmapImageRep(cgImage: last.image)))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            file.retireContent()
        }
    }

    func testLongGIFDecodeStaysBoundedAndClosingReleasesThePoster() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = root.appending(path: "240 frames.gif")
        let frameCount = 240
        let width = 640
        let height = 480
        let bytes = try makeLongGIF(width: width, height: height, count: frameCount)
        try bytes.write(to: fixture)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }

        let baseline = residentMiB()
        var peak = baseline
        var retained = baseline
        let started = ContinuousClock.now
        for cycle in 0..<3 {
            project.openLocalFile(fixture.path)
            guard case .file(let file)? = project.selectedTab?.content else {
                return XCTFail("Project did not open the GIF as a file tab")
            }
            file.loadIfNeeded()
            try await waitFor { file.gifFramesRequest() != nil }
            let load = try XCTUnwrap(file.gifFramesRequest())
            let playback = try XCTUnwrap(file.gifPlayback)
            let firstFrameStart = ContinuousClock.now
            do {
                let frames = try await load()
                XCTAssertEqual(frames.count, frameCount)
                for index in 0..<frames.count {
                    let frame = try await frames.read(index)
                    if index == 0 {
                        print("GIF_DECODE cycle=\(cycle) first_native_frame=\(firstFrameStart.duration(to: .now))")
                        XCTAssertFalse(isGreen(NSBitmapImageRep(cgImage: frame.image)))
                    } else if index == frames.count - 1 {
                        XCTAssertTrue(isGreen(NSBitmapImageRep(cgImage: frame.image)))
                    }
                    XCTAssertEqual(frame.image.width, width)
                    XCTAssertEqual(frame.image.height, height)
                    peak = max(peak, residentMiB())
                }
            }

            let running = Task { await playback.play(automaticallyPlays: true, load: load) }
            defer { running.cancel() }
            try await waitFor { playback.image != nil }
            project.closeContent(.file(file))
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertNil(file.gifPlayback)
            XCTAssertNil(playback.image)
            if case .image = file.content { XCTFail("A closed file tab still holds its decoded poster") }
            await running.value
            retained = max(retained, residentMiB())
        }

        print("GIF_DECODE frames=\(frameCount * 3) elapsed=\(started.duration(to: .now)) rss_base_mib=\(baseline) rss_peak_mib=\(peak) rss_after_close_mib=\(retained)")
        let fullFrameSetMiB = Double(frameCount * width * height * 4) / 1_048_576
        XCTAssertLessThan(peak - baseline, fullFrameSetMiB / 2, "RSS must stay well below one full set of decoded frames")
        XCTAssertLessThan(retained - baseline, fullFrameSetMiB / 3, "Closing must not retain the decoded frame set")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [fixture.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: fixture), bytes)
    }

    func testFileSVGKeepsIndependentViewportAcrossSourceRemountAndRename() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func artwork(width: Int = 1200, height: Int = 900, color: String) -> Data {
            Data("""
                <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)">
                  <rect width="\(width)" height="\(height)" fill="\(color)"/>
                  <circle cx="300" cy="350" r="80" fill="white"/>
                </svg>
                """.utf8)
        }
        let a = root.appending(path: "First.svg")
        let b = root.appending(path: "Second.svg")
        let firstBytes = artwork(color: "red")
        let secondBytes = artwork(color: "blue")
        try firstBytes.write(to: a)
        try secondBytes.write(to: b)
        let first = FileTab(path: a.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let second = FileTab(path: b.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await first.waitForText()
        try await second.waitForText()
        let frame = CGRect(x: 0, y: 0, width: 400, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); first.retireContent(); second.retireContent() }
        window.orderBack(nil)

        func mounted(_ host: NSView, width: Int = 1200, height: Int = 900) async throws -> SVGPreviewScrollView {
            try await waitFor("Mount the requested SVG canvas") {
                host.layoutSubtreeIfNeeded()
                return previewScroll(in: host)?.documentView?.subviews.first?.frame.size == CGSize(width: width, height: height)
            }
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(previewScroll(in: host) as? SVGPreviewScrollView)
        }
        func mount(_ file: FileTab) async throws -> (NSHostingView<FileViewerView>, SVGPreviewScrollView) {
            let host = NSHostingView(rootView: FileViewerView(file: file))
            window.contentView = host
            return (host, try await mounted(host))
        }
        func position(_ view: SVGPreviewScrollView, zoom: CGFloat, origin: CGPoint) -> CGPoint {
            view.setZoom(zoom, at: CGPoint(x: 600, y: 450))
            view.contentView.scroll(to: origin)
            view.reflectScrolledClipView(view.contentView)
            return CGPoint(x: view.contentView.bounds.midX, y: view.contentView.bounds.midY)
        }
        func assertPosition(_ view: SVGPreviewScrollView, scale: CGFloat, center: CGPoint,
                            file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(view.pixelScale, scale, accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(view.contentView.bounds.midX, center.x, accuracy: 2, file: file, line: line)
            XCTAssertEqual(view.contentView.bounds.midY, center.y, accuracy: 2, file: file, line: line)
        }
        let (firstHost, firstView) = try await mount(first)
        let firstCenter = position(firstView, zoom: 3, origin: CGPoint(x: 150, y: 210))
        assertPosition(firstView, scale: 3, center: firstCenter)
        first.setFilePreview(false)
        try await waitFor("Source must unmount the SVG view") { previewScroll(in: firstHost) == nil }
        first.setFilePreview(true)
        let afterSource = try await mounted(firstHost)
        assertPosition(afterSource, scale: 3, center: firstCenter)

        let (_, secondView) = try await mount(second)
        XCTAssertLessThan(secondView.pixelScale, 1)
        let secondCenter = position(secondView, zoom: 2.5, origin: CGPoint(x: 440, y: 290))
        window.setContentSize(NSSize(width: 620, height: 460))
        let (_, firstAgain) = try await mount(first)
        assertPosition(firstAgain, scale: 3, center: firstCenter)
        let (_, secondAgain) = try await mount(second)
        assertPosition(secondAgain, scale: 2.5, center: secondCenter)

        let renamed = root.appending(path: "Renamed.svg")
        try FileManager.default.moveItem(at: a, to: renamed)
        first.updatePath(renamed.path)
        let (renamedHost, renamedView) = try await mount(first)
        assertPosition(renamedView, scale: 3, center: firstCenter)
        XCTAssertEqual(try Data(contentsOf: renamed), firstBytes)
        XCTAssertEqual(try Data(contentsOf: b), secondBytes)

        let replacement = artwork(width: 300, height: 200, color: "green")
        try replacement.write(to: renamed, options: .atomic)
        first.reloadFromDiskIfClean()
        let reloaded = try await mounted(renamedHost, width: 300, height: 200)
        let fit = min(reloaded.contentView.frame.width / 300, reloaded.contentView.frame.height / 200)
        assertPosition(reloaded, scale: fit * window.backingScaleFactor, center: CGPoint(x: 150, y: 100))
        XCTAssertFalse(first.isDirty)
        XCTAssertEqual(try Data(contentsOf: renamed), replacement)
        first.retireContent()
        try await waitFor("Close releases the SVG canvas") { previewScroll(in: renamedHost) == nil }
        XCTAssertTrue(reloaded.documentView?.subviews.isEmpty == true)
    }

    func testFileImageRemountKeepsItsActualZoomAndPanAtANewWindowSize() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Position.gif")
        let bytes = try makeLongGIF(width: 1200, height: 900, count: 1)
        try bytes.write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let frame = CGRect(x: -2000, y: -2000, width: 400, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); file.retireContent() }
        window.orderBack(nil)

        func mount() async throws -> ImageAnnotationViewport {
            let previous = file.annotationViewport
            let host = NSHostingView(rootView: FileViewerView(file: file, presentationWindow: { window }))
            window.contentView = host
            try await waitFor("Mount the annotatable single-frame raster") {
                host.layoutSubtreeIfNeeded()
                return file.annotationViewport !== previous && file.annotationViewport?.hasLayout == true
            }
            XCTAssertNil(previewScroll(in: host))
            return try XCTUnwrap(file.annotationViewport)
        }
        func waitForPosition(_ position: PreviewScrollView.Position, in canvas: ImageAnnotationViewport) async throws {
            try await waitFor("Restore the original pixel scale and center") {
                guard let actual = canvas.storedPosition else { return false }
                return actual.pixelScale == position.pixelScale &&
                    abs(actual.center.x - position.center.x) <= 2 && abs(actual.center.y - position.center.y) <= 2
            }
        }

        let first = try await mount()
        first.setZoom(.pixels(3), at: first.layout.viewportCenter)
        try await waitFor("Report the first zoom") { file.graphicViewportPosition?.pixelScale == 3 }
        let offset = CGPoint(x: 150, y: 210)
        first.pan(to: offset)
        try await waitFor("Report the actual pan") {
            hypot(first.layout.contentOffset.x - offset.x, first.layout.contentOffset.y - offset.y) < 1 &&
                file.graphicViewportPosition == first.storedPosition
        }
        let position = try XCTUnwrap(file.graphicViewportPosition)

        window.contentView = NSView(frame: frame)
        try await waitFor("Retire the old canvas on unmount") { !first.installed }
        window.setContentSize(NSSize(width: 620, height: 460))
        let remounted = try await mount()
        XCTAssertFalse(remounted === first)
        try await waitForPosition(position, in: remounted)

        let hostDuringRename = try XCTUnwrap(window.contentView)
        let document = try XCTUnwrap(file.imageAnnotations)
        XCTAssertTrue(remounted.canControl(in: window))
        document.begin()
        document.tool = .arrow
        document.commitGesture(from: CGPoint(x: 180, y: 625), to: CGPoint(x: 290, y: 715))
        let beforeRename = file.fileContentRevision
        try await waitFor("Publish annotation pixels before the original is renamed") {
            remounted.composition.frame?.revision == beforeRename
        }
        let positionDuringRename = try XCTUnwrap(remounted.storedPosition)

        let renamed = root.appending(path: "Renamed.gif")
        try FileManager.default.moveItem(at: url, to: renamed)
        file.updatePath(renamed.path)
        XCTAssertNotEqual(file.fileContentRevision, beforeRename)
        try await waitFor("Rebind the still-mounted SwiftUI canvas and publish its marks at the new path") {
            hostDuringRename.layoutSubtreeIfNeeded()
            return file.annotationViewport === remounted && remounted.canControl(in: window) &&
                remounted.composition.frame?.revision == file.fileContentRevision
        }
        XCTAssertTrue(window.contentView === hostDuringRename)
        XCTAssertTrue(file.imageAnnotations === document)
        try await waitForPosition(positionDuringRename, in: remounted)
        let newFrame = try XCTUnwrap(remounted.composition.frame)
        XCTAssertEqual(newFrame.state.layers.map(\.kind), [.arrow])
        XCTAssertEqual(try Data(contentsOf: renamed), bytes)

        document.cancel()
        try await waitFor("Distinguish a subsequently replaced image from a rename") { !file.isDirty }
        remounted.zoom(.reset)
        try await waitFor("Reset the saved position on Fit") { file.graphicViewportPosition == nil }
        let fitted = try await mount()
        XCTAssertTrue(fitted.isFitting)
        XCTAssertLessThan(fitted.layout.pixelScale, 3)
        let fitCenter = fitted.layout.imagePoint(for: fitted.layout.viewportCenter)
        XCTAssertEqual(fitCenter.x, 600, accuracy: 2)
        XCTAssertEqual(fitCenter.y, 450, accuracy: 2)
        fitted.setZoom(.pixels(3), at: fitted.layout.viewportCenter)
        try await waitFor("Report zoom before replacing the source") { file.graphicViewportPosition?.pixelScale == 3 }

        let revision = file.reloadRevision
        let replacement = try makeLongGIF(width: 300, height: 200, count: 1)
        try replacement.write(to: renamed, options: .atomic)
        let sameHost = try XCTUnwrap(window.contentView)
        file.reloadFromDiskIfClean()
        try await waitFor("An accepted pixel revision replaces only its canvas in the same SwiftUI host") {
            sameHost.layoutSubtreeIfNeeded()
            guard let viewport = file.annotationViewport else { return false }
            return file.reloadRevision > revision && viewport !== fitted && viewport.hasLayout
        }
        let reloaded = try XCTUnwrap(file.annotationViewport)
        XCTAssertTrue(window.contentView === sameHost)
        XCTAssertFalse(fitted.installed)
        XCTAssertFalse(fitted.hasLayout)
        XCTAssertNil(fitted.details.patch)
        XCTAssertNil(fitted.composition.frame)
        XCTAssertTrue(reloaded.isFitting)
        XCTAssertEqual(reloaded.layout.pixelScale, 1, accuracy: 0.001)
        XCTAssertEqual(reloaded.layout.extent.size, CGSize(width: 300, height: 200))
        XCTAssertEqual(try Data(contentsOf: renamed), replacement)
    }

    func testRasterDetailIsReleasedBelowThumbnailScaleAndIgnoresLateDecode() async throws {
        try await checkRasterDetail(size: CGSize(width: 1024, height: 768),
                                    thumbnailSize: CGSize(width: 512, height: 384))
    }

    func testOnePixelWideThumbnailStillLoadsOriginalHeight() async throws {
        try await checkRasterDetail(size: CGSize(width: 1, height: 768),
                                    thumbnailSize: CGSize(width: 1, height: 384))
    }

    private func checkRasterDetail(size: CGSize, thumbnailSize: CGSize) async throws {
        let thumbnail = try solidRaster(size: thumbnailSize, color: .red)
        var reads = 0
        var cancelledReads = 0
        weak var lastDetail: CGImage?
        var pending: CheckedContinuation<CGImage, any Error>?
        defer { pending?.resume(throwing: CancellationError()) }
        let host = NSHostingView(rootView: ImageInspector(
            image: RasterPreview(poster: thumbnail, pixelSize: size),
            loadOriginal: {
                reads += 1
                if reads == 2 {
                    let lateImage = try await withCheckedThrowingContinuation { pending = $0 }
                    if Task.isCancelled { cancelledReads += 1 }
                    return .whole(lateImage)
                }
                let detail = try self.solidRaster(size: size, color: .green)
                lastDetail = detail
                return .whole(detail)
            }
        ))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 170, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        try await waitFor { previewScroll(in: host) != nil }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(previewScroll(in: host))
        let anchor = CGPoint(x: size.width / 2, y: size.height / 2)
        XCTAssertLessThan(scroll.pixelScale, 0.5)
        XCTAssertEqual(reads, 0, "Fit at \(scroll.pixelScale) does not need the original")
        scroll.actualSize()
        try await waitFor("Draw the original pixels") { lastDetail != nil && isGreen(scroll) }
        XCTAssertEqual(reads, 1)

        scroll.setZoom(0.25, at: anchor)
        try await waitFor("Drop original pixels when the poster can satisfy the viewport") {
            lastDetail == nil && !isGreen(scroll)
        }
        scroll.actualSize()
        try await waitFor("Request fresh detail after zooming back in") { pending != nil }
        scroll.setZoom(0.25, at: anchor)
        pending?.resume(returning: try solidRaster(size: size, color: .green))
        pending = nil
        try await waitFor("Cancel the detail request that is no longer needed") { cancelledReads == 1 }
        XCTAssertFalse(isGreen(scroll), "A late decode must not replace the poster")

        scroll.actualSize()
        try await waitFor("Render the new detail request") { reads == 3 && isGreen(scroll) }
        XCTAssertEqual(scroll.pixelScale, 1, accuracy: 0.001)
    }

    func testRasterPixelGeometryIgnoresPrintDPIAcrossColorFormatsAndEXIFOrientations() async throws {
        let gray = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let width = 64, height = 32
        var fixtures: [(String, CGImage)] = []
        for (space, depth, alpha) in [(gray, 8, CGImageAlphaInfo.none), (gray, 16, .none),
                                      (p3, 8, .premultipliedLast), (p3, 16, .premultipliedLast)] {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                bitsPerComponent: depth, bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue))
            for y in 0..<2 {
                for x in 0..<2 {
                    let value = CGFloat(1 + x + 2 * y) / 5
                    let components = space.model == .monochrome ? [value, 1] : [value, 1 - value, 0.35, value]
                    context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: components)))
                    context.fill(CGRect(x: x * width / 2, y: y * height / 2, width: width / 2, height: height / 2))
                }
            }
            fixtures.append(("\(space.model.rawValue)-\(depth)", try XCTUnwrap(context.makeImage())))
        }
        let palette: [UInt8] = [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]
        let indexed = try XCTUnwrap(CGColorSpace(indexedBaseSpace: p3, last: 3, colorTable: palette))
        let indices = Data((0..<(width * height)).map { UInt8(($0 % width) / (width / 2) + 2 * (($0 / width) / (height / 2))) })
        let provider = try XCTUnwrap(CGDataProvider(data: indices as CFData))
        fixtures.append(("indexed", try XCTUnwrap(CGImage(width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: indexed,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))))

        for (label, raw) in fixtures {
            for format in [UTType.png, .tiff] {
                for orientation in 1...8 {
                    let data = NSMutableData()
                    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil))
                    CGImageDestinationAddImage(destination, raw, [
                        kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 144,
                        kCGImagePropertyOrientation: orientation,
                    ] as CFDictionary)
                    XCTAssertTrue(CGImageDestinationFinalize(destination))
                    let source = try XCTUnwrap(RasterPreview.source(data as Data))
                    let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                    XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int, orientation)
                    XCTAssertNotEqual(properties[kCGImagePropertyDPIWidth] as? Double, properties[kCGImagePropertyDPIHeight] as? Double)
                    let decodedRaw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                    XCTAssertEqual(decodedRaw.bitsPerComponent, raw.bitsPerComponent)
                    if label == "indexed" { XCTAssertEqual(decodedRaw.colorSpace?.model, .indexed) }
                    let size = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
                    let name = "\(label) \(format) EXIF \(orientation)"
                    let preview = try XCTUnwrap(RasterPreview.decode(source, maximumDimension: 16), name)
                    XCTAssertEqual(preview.pixelSize, size, name)
                    XCTAssertEqual(CGSize(width: preview.poster.width, height: preview.poster.height),
                                   orientation >= 5 ? CGSize(width: 8, height: 16) : CGSize(width: 16, height: 8), name)
                    let detail = try RasterPreview.original(data as Data, source: source, size: size)
                    guard case .region(.encoded(let encoded), _, _) = detail else {
                        return XCTFail("Expected encoded region for \(name)")
                    }
                    XCTAssertEqual(encoded.codec, format == .png ? .png : .tiff, name)
                    let patch = try await detail.render(CGRect(origin: .zero, size: size))
                    XCTAssertEqual(patch.rect.size, size, name)
                    XCTAssertEqual(CGSize(width: patch.image.width, height: patch.image.height), size, name)
                    XCTAssertEqual(patch.image.bitsPerComponent, raw.bitsPerComponent, name)
                    // Compare actual rendered colors in one output space. AppKit's
                    // direct indexed-image bitmap conversion can reinterpret its ICC palette.
                    func displayBitmap(_ image: CGImage) throws -> NSBitmapImageRep {
                        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                            bitsPerComponent: 16, bytesPerRow: 0, space: p3,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                        context.interpolationQuality = .none
                        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                        return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
                    }
                    let reference = try displayBitmap(decodedRaw)
                    let actual = try displayBitmap(patch.image)
                    let request = CGRect(x: 3, y: size.height / 2 - 7, width: size.width / 2 + 4, height: 13)
                    let cropped = try await detail.render(request)
                    XCTAssertEqual(cropped.rect, request, name)
                    let expectedRegion = try XCTUnwrap(patch.image.cropping(to: CGRect(x: request.minX,
                        y: size.height - request.maxY, width: request.width, height: request.height)))
                    try assertRasterPixels(cropped.image, match: expectedRegion, tolerance: 257, name: name)
                    for (x, y) in [(4, 4), (Int(size.width) - 5, 4), (4, Int(size.height) - 5),
                                   (Int(size.width) - 5, Int(size.height) - 5)] {
                        let expectedCoordinate: (Int, Int)
                        switch orientation {
                        case 2: expectedCoordinate = (width - 1 - x, y)
                        case 3: expectedCoordinate = (width - 1 - x, height - 1 - y)
                        case 4: expectedCoordinate = (x, height - 1 - y)
                        case 5: expectedCoordinate = (y, x)
                        case 6: expectedCoordinate = (y, height - 1 - x)
                        case 7: expectedCoordinate = (width - 1 - y, height - 1 - x)
                        case 8: expectedCoordinate = (width - 1 - y, x)
                        default: expectedCoordinate = (x, y)
                        }
                        let expected = try XCTUnwrap(reference.colorAt(x: expectedCoordinate.0, y: expectedCoordinate.1)?.usingColorSpace(.displayP3), name)
                        let pixel = try XCTUnwrap(actual.colorAt(x: x, y: y)?.usingColorSpace(.displayP3), name)
                        XCTAssertEqual(pixel.redComponent, expected.redComponent, accuracy: 0.025, name)
                        XCTAssertEqual(pixel.greenComponent, expected.greenComponent, accuracy: 0.025, name)
                        XCTAssertEqual(pixel.blueComponent, expected.blueComponent, accuracy: 0.025, name)
                        XCTAssertEqual(pixel.alphaComponent, expected.alphaComponent, accuracy: 0.01, name)
                    }
                }
            }
        }
    }

    func testRegionalRasterPreservesEXIFMirroringAndDisplayP3AtClippedEdges() async throws {
        let size = CGSize(width: 600, height: 300)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let colors: [(CGRect, [CGFloat])] = [
            (CGRect(origin: .zero, size: size), [0.9, 0.1, 0.15, 1.0]),
            (CGRect(x: 0, y: 100, width: 310, height: 200), [0.1, 0.8, 0.2, 1.0]),
            (CGRect(x: 310, y: 175, width: 290, height: 125), [0.06, 0.09, 0.9, 1.0]),
        ]
        for (rect, components) in colors {
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: components)))
            context.fill(rect)
        }
        let raw = try XCTUnwrap(context.makeImage())
        for format in [UTType.jpeg, .heic] {
            for orientation in 1...8 {
                let bytes = NSMutableData()
                let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                    bytes, format.identifier as CFString, 1, nil
                ))
                CGImageDestinationAddImage(destination, raw, [
                    kCGImagePropertyOrientation: orientation,
                    kCGImageDestinationLossyCompressionQuality: 1.0,
                ] as CFDictionary)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
                let source = try XCTUnwrap(RasterPreview.source(bytes as Data))
                let reference = try XCTUnwrap(RasterPreview.decode(source, maximumDimension: 600))
                let detail = try RasterPreview.original(bytes as Data, source: source, size: reference.pixelSize)
                guard case .region = detail else {
                    return XCTFail("Expected regional ImageIO for \(format) EXIF \(orientation)")
                }
                let request = CGRect(x: detail.bounds.width - 39, y: -8, width: 57, height: 76)
                let patch = try await detail.render(request)
                XCTAssertEqual(patch.rect, request.intersection(detail.bounds))
                XCTAssertEqual(patch.image.width, 39)
                XCTAssertEqual(patch.image.height, 68)
                let expected = try XCTUnwrap(reference.poster.cropping(to: CGRect(
                    x: patch.rect.minX, y: detail.bounds.height - patch.rect.maxY,
                    width: patch.rect.width, height: patch.rect.height
                )))
                let actualBitmap = NSBitmapImageRep(cgImage: patch.image)
                let referenceBitmap = NSBitmapImageRep(cgImage: expected)
                for sample in [CGPoint(x: 2, y: 2), CGPoint(x: 22, y: 59), CGPoint(x: 37, y: 65)] {
                    let actualPixel = try XCTUnwrap(actualBitmap.colorAt(x: Int(sample.x), y: Int(sample.y))?
                        .usingColorSpace(.displayP3))
                    let expectedPixel = try XCTUnwrap(referenceBitmap.colorAt(x: Int(sample.x), y: Int(sample.y))?
                        .usingColorSpace(.displayP3))
                    let description = "\(format) EXIF \(orientation) at \(sample)"
                    XCTAssertEqual(actualPixel.redComponent, expectedPixel.redComponent, accuracy: 0.025, description)
                    XCTAssertEqual(actualPixel.greenComponent, expectedPixel.greenComponent, accuracy: 0.025, description)
                    XCTAssertEqual(actualPixel.blueComponent, expectedPixel.blueComponent, accuracy: 0.025, description)
                }
            }
        }
    }

    func testRegionalRasterPanSupersedesHeldCropWithoutRereadingOrQueuingEveryViewport() async throws {
        let size = CGSize(width: 1800, height: 240)
        let poster = try solidRaster(size: CGSize(width: 900, height: 120), color: .red)
        let original = try solidRaster(size: size, color: .green)
        let gate = RasterCropGate()
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 170, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = RasterScrollView(frame: try XCTUnwrap(window.contentView).bounds, renderDetail: gate.render)
        var pendingRead: CheckedContinuation<Void, Never>?
        defer { scroll.retire(); gate.releaseAll(); pendingRead?.resume(); window.close() }
        window.contentView = scroll
        var reads = 0
        var detailFailed = false
        mountRaster(scroll, image: RasterPreview(poster: poster, pixelSize: size), load: {
            reads += 1
            if reads == 1 { await withCheckedContinuation { pendingRead = $0 } }
            return .region(.native(original), .identity, .up)
        }, onDetailFailure: { detailFailed = $0 })
        scroll.actualSize()
        try await waitFor("The original bytes are still loading") { pendingRead != nil }
        for x in [100.0, 1700, 100, 900] { panRaster(scroll, to: x) }
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(gate.requests.isEmpty)
        pendingRead?.resume()
        pendingRead = nil
        try await waitFor("First regional pixel request is in flight") { gate.requests.count == 1 }
        XCTAssertTrue(gate.requests[0].contains(CGPoint(x: 900, y: 120)))

        for _ in 0..<12 { scroll.reflectScrolledClipView(scroll.contentView) }
        XCTAssertEqual(gate.requests.count, 1)
        panRaster(scroll, to: 1700)
        try await waitFor("New disjoint viewport should start without waiting on the old renderer") {
            gate.requests.count == 2 && gate.cancelled.contains(0)
        }
        XCTAssertTrue(gate.requests[1].contains(CGPoint(x: 1700, y: 120)))
        for x in [100.0, 900, 1700, 100, 900, 100] { panRaster(scroll, to: x) }
        try await waitFor("Obsolete replacement is also cancelled") { gate.cancelled.contains(1) }
        XCTAssertEqual(gate.requests.count, 2, "Two held crops are the physical limit, not a queue of areas")
        XCTAssertEqual(reads, 1)

        gate.release(0)
        try await waitFor("Only the latest pending viewport starts when a decoder frees") { gate.requests.count == 3 }
        XCTAssertTrue(gate.requests[2].contains(CGPoint(x: 100, y: 120)))
        XCTAssertFalse(rasterIsGreen(scroll, column: 900), "A superseded patch may not briefly publish")
        gate.release(2)
        try await waitFor("The current viewport publishes its original pixels") { rasterIsGreen(scroll, column: 100) }
        gate.release(1, failing: true)
        try await waitFor("The obsolete held renderer has completed") { gate.finished.contains(1) }
        XCTAssertFalse(rasterIsGreen(scroll, column: 1700))
        XCTAssertFalse(detailFailed, "An obsolete failure is not an error for the current viewport")
        XCTAssertEqual(gate.requests.count, 3)
        XCTAssertEqual(gate.peakPending, 2)
        XCTAssertEqual(reads, 1)

        panRaster(scroll, to: 900)
        try await waitFor("Another region is decoding before native unmount") { gate.requests.count == 4 }
        window.contentView = NSView()
        try await waitFor("Switching away cancels work even before native view dismantle") { gate.cancelled.contains(3) }
        XCTAssertNil(scroll.window)
        gate.release(3)
        try await waitFor("Unmounted renderer has completed without publishing") { gate.finished.contains(3) }
        XCTAssertFalse(rasterIsGreen(scroll, column: 900))
        XCTAssertEqual(reads, 1)
    }

    func testProjectCloseRetiresRasterWhileHeldCropAndStaleMountRemainAlive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Pending.png")
        let neighborURL = root.appending(path: "Neighbor.png")
        let size = CGSize(width: 5000, height: 160)
        func png(_ size: CGSize, color: NSColor) throws -> Data {
            let bytes = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try solidRaster(size: size, color: color), nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return bytes as Data
        }
        let raw = try png(size, color: .green)
        try raw.write(to: url)
        try raw.write(to: neighborURL)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openLocalFile(neighborURL.path)
        let neighbor = try XCTUnwrap(project.selectedTab)
        project.openLocalFile(url.path)
        let pane = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = pane.content, case .file(let other) = neighbor.content else {
            return XCTFail("Expected the actual Project file tabs")
        }
        file.loadIfNeeded()
        other.loadIfNeeded()
        try await waitFor("Open and validate both PNGs") {
            guard case .image = file.content, case .image = other.content else { return false }
            return file.imageAnnotations != nil
        }
        guard case .image = file.content, case .image = other.content else { return }
        let document = try XCTUnwrap(file.imageAnnotations)
        let load = try XCTUnwrap(file.originalImageRequest())
        let otherLoad = try XCTUnwrap(other.originalImageRequest())
        let revision = file.fileContentRevision
        let gate = RasterCropGate()
        let otherGate = RasterCropGate()
        let firstViewport = ImageAnnotationViewport(details: RasterDetailPresentation(render: gate.render))
        let secondViewport = ImageAnnotationViewport(details: RasterDetailPresentation(render: otherGate.render))
        defer {
            firstViewport.retire(); secondViewport.retire()
            gate.releaseAll(); otherGate.releaseAll()
        }
        let visible = CGRect(x: 2410, y: 12, width: 170, height: 140)
        let bounds = CGRect(origin: .zero, size: size)
        var reads = 0
        func configureOld(visible rect: CGRect = visible) {
            firstViewport.install(file: file, revision: revision, window: nil)
            guard firstViewport.installed else { return }
            firstViewport.details.update(revision: revision, visible: rect, extent: bounds, load: {
                reads += 1
                return try await load()
            }, isCurrent: { [weak file] in file?.fileContentRevision == revision })
        }
        let otherRevision = other.fileContentRevision
        secondViewport.install(file: other, revision: otherRevision, window: nil)
        secondViewport.details.update(revision: otherRevision, visible: visible, extent: bounds, load: otherLoad,
                                      isCurrent: { [weak other] in other?.fileContentRevision == otherRevision })
        configureOld()
        try await waitFor("Hold separate real PNG crops in two registered SwiftUI owners") {
            gate.requests.count == 1 && otherGate.requests.count == 1
        }
        XCTAssertTrue(file.annotationViewport === firstViewport)
        XCTAssertTrue(other.annotationViewport === secondViewport)

        document.begin()
        document.tool = .rectangle
        document.commitGesture(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 65, y: 70))
        XCTAssertTrue(file.isDirty)
        let draft = document.state
        let selection = document.selection
        configureOld(visible: visible.offsetBy(dx: 10, dy: 0))
        XCTAssertEqual(document.selection, selection)
        XCTAssertEqual(document.state, draft)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))

        project.close(pane)
        try await waitFor("Project close saves accepted annotations before retiring pixels") {
            project.tabs.map(\.id) == [neighbor.id]
        }
        let accepted = try Data(contentsOf: sidecar)
        XCTAssertFalse(firstViewport.installed, "Project close retires the editor even if its owner is still retained")
        XCTAssertNil(file.annotationViewport)
        XCTAssertNil(firstViewport.details.source, "The closed owner must release decoded source pixels immediately")
        XCTAssertNil(firstViewport.details.patch)
        XCTAssertNil(firstViewport.composition.frame)
        XCTAssertTrue(other.annotationViewport === secondViewport)
        XCTAssertNotNil(secondViewport.details.source)
        try await waitFor("Actual Project close must cancel only its held crop") { gate.cancelled.contains(0) }
        XCTAssertFalse(otherGate.cancelled.contains(0))
        otherGate.release(0)
        try await waitFor("The surviving neighbor finishes while the closed crop is still held") {
            otherGate.finished.contains(0)
        }
        configureOld()
        XCTAssertNil(file.annotationViewport, "A later stale attachment cannot reclaim a closed tab")
        XCTAssertNil(firstViewport.details.patch)

        project.openLocalFile(url.path)
        let reopened = try XCTUnwrap(project.selectedTab)
        guard case .file(let current) = reopened.content else { return XCTFail("Expected a fresh raster file") }
        XCTAssertFalse(current === file)
        current.loadIfNeeded()
        try await waitFor("Reopen the accepted annotation sidecar") { current.imageAnnotations != nil }
        XCTAssertEqual(current.imageAnnotations?.state, draft)
        gate.release(0)
        try await waitFor("Close left no held renderer") { gate.finished.contains(0) }
        XCTAssertNil(firstViewport.details.patch)
        let neighborPatch = try XCTUnwrap(secondViewport.details.patch)
        XCTAssertTrue(neighborPatch.rect.contains(CGPoint(x: 2500, y: 80)))
        let pixels = NSBitmapImageRep(cgImage: neighborPatch.image)
        XCTAssertGreaterThan(try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)).greenComponent, 0.9)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(try Data(contentsOf: url), raw)
        XCTAssertEqual(try Data(contentsOf: neighborURL), raw)
        XCTAssertEqual(try Data(contentsOf: sidecar), accepted)
    }

    private func mountRaster(_ scroll: RasterScrollView, image: RasterPreview, load: (() async throws -> RasterDetail)?,
                             file: FileTab? = nil, revision: String = "", onDetailFailure: @escaping (Bool) -> Void = { _ in }) {
        scroll.update(image, loadOriginal: load, animationFrame: nil, paused: nil, toggleAnimation: nil,
                      resourceRevision: revision, viewportPosition: nil, onViewportPositionChange: nil,
                      file: file, onFocused: {}, onDetailFailure: onDetailFailure)
        scroll.layoutSubtreeIfNeeded()
    }

    private func panRaster(_ scroll: PreviewScrollView, to column: CGFloat) {
        let frame = scroll.contentView.bounds
        let target = CGRect(x: column - frame.width / 2, y: frame.minY, width: frame.width, height: frame.height)
        scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func rasterIsGreen(_ scroll: PreviewScrollView, column: Int) -> Bool {
        let y = (scroll.documentView?.bounds.midY ?? 0).rounded(.down)
        return renderedBitmap(scroll, region: CGRect(x: CGFloat(column), y: y, width: 1, height: 1)).map(isGreen) == true
    }

    @MainActor
    private final class RasterCropGate {
        private(set) var requests: [CGRect] = []
        private(set) var cancelled: Set<Int> = []
        private(set) var finished: Set<Int> = []
        private var pending: [Int: CheckedContinuation<Bool, Never>] = [:]
        private(set) var peakPending = 0
        private var released = false

        func render(_ detail: RasterDetail, _ rect: CGRect) async throws -> RasterDetail.Patch {
            let patch = try await detail.render(rect)
            let index = requests.count
            requests.append(rect)
            defer { finished.insert(index) }
            let failed = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if released { continuation.resume(returning: false); return }
                    pending[index] = continuation
                    peakPending = max(peakPending, pending.count)
                }
            } onCancel: {
                Task { @MainActor in self.cancelled.insert(index) }
            }
            if failed { throw CocoaError(.fileReadCorruptFile) }
            // The actual pixels have already been decoded and can arrive late
            // even on cancellation, as when a native decoder is not interruptible.
            return patch
        }

        func release(_ index: Int, failing: Bool = false) {
            pending.removeValue(forKey: index)?.resume(returning: failing)
        }

        func releaseAll() {
            released = true
            for index in Array(pending.keys) { release(index) }
        }
    }

    func testNativeViewportReplacesRegionalPixelsWhenPannedWithoutReadingAgain() async throws {
        for format in [UTType.jpeg, .png, .tiff] {
            try await assertNativeViewportReplacesRegionalPixels(format: format)
        }
    }

    private func assertNativeViewportReplacesRegionalPixels(format: UTType) async throws {
        let size = CGSize(width: 1800, height: 240)
        let thumbnail = try solidRaster(size: CGSize(width: 900, height: 120), color: .red)
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            bytes, format.identifier as CFString, 1, nil
        ))
        let options: [CFString: Any]? = format == .tiff
            ? [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] : nil
        CGImageDestinationAddImage(destination, try solidRaster(size: size, color: .green), options as CFDictionary?)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(RasterPreview.source(bytes as Data))
        let detail = try RasterPreview.original(bytes as Data, source: source, size: size)
        guard case .region = detail else { return XCTFail("Expected regional pixels for \(format)") }
        var reads = 0
        let host = NSHostingView(rootView: ImageInspector(
            image: RasterPreview(poster: thumbnail, pixelSize: size),
            loadOriginal: { reads += 1; return detail }
        ))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 170, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        try await waitFor { previewScroll(in: host) != nil }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(previewScroll(in: host))
        func green(_ column: Int) -> Bool { rasterIsGreen(scroll, column: column) }
        scroll.actualSize()
        try await waitFor { green(900) }
        XCTAssertFalse(green(20))
        XCTAssertFalse(green(1700))
        panRaster(scroll, to: 20)
        try await waitFor { green(20) && !green(900) }
        for column in [900.0, 20, 900, 20, 1700] { panRaster(scroll, to: column) }
        try await waitFor { green(1700) && !green(20) && !green(900) }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(scroll.pixelScale, 1, accuracy: 0.001)
        scroll.fit()
        try await waitFor { !green(1700) }
    }

    func testCMYKJPEGUsesTheBoundedWholeDecodeWithoutLosingColor() async throws {
        let width = 120
        let height = 60
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericCMYK))
        var channels = Data(count: width * height * 4)
        for offset in stride(from: 0, to: channels.count, by: 4) { channels[offset] = 255 }
        let provider = try XCTUnwrap(CGDataProvider(data: channels as CFData))
        let cyan = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .relativeColorimetric
        ))
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            jpeg, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, cyan, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(RasterPreview.source(jpeg as Data))
        let reference = try XCTUnwrap(CGImageSourceCreateWithData(jpeg, nil))
        let raw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(reference, 0, nil))
        XCTAssertEqual(raw.colorSpace?.model, .cmyk)
        let size = CGSize(width: width, height: height)
        let detail = try RasterPreview.original(jpeg as Data, source: source, size: size)
        guard case .whole = detail else { return XCTFail("The RGB region path must not reinterpret CMYK pixels") }
        let patch = try await detail.render(CGRect(x: 30, y: 20, width: 20, height: 20))
        XCTAssertEqual(patch.rect.size, size)
        let output = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func pixel(from image: CGImage) throws -> [Double] {
            let reader = try XCTUnwrap(CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: output, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            reader.interpolationQuality = .none
            reader.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            let bytes = try XCTUnwrap(reader.data).assumingMemoryBound(to: UInt8.self)
            let offset = 4 * reader.bytesPerRow + 4 * 4
            return (0..<3).map { Double(bytes[offset + $0]) / 255 }
        }
        let expected = try pixel(from: raw)
        let original = try pixel(from: cyan)
        XCTAssertGreaterThan(original[1] - original[0], 0.4, "Uncompressed CMYK: \(original)")
        XCTAssertGreaterThan(expected[1] - expected[0], 0.4, "Native JPEG: \(expected)")
        XCTAssertGreaterThan(expected[2] - expected[0], 0.4, "Native JPEG: \(expected)")
        for (actual, expected) in zip(try pixel(from: patch.image), expected) {
            XCTAssertEqual(actual, expected, accuracy: 0.02)
        }
    }

    func testPNGRegionsAcrossPackedSamplesTransparencyAndAdam7Passes() async throws {
        // 19x15 PNGs: independent specification-order rows with filter 0,
        // including odd-width packed samples, tRNS and all seven Adam7 passes.
        let fixtures = RasterRegionFixtures.png
        for (name, encoded) in fixtures {
            let bytes = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), name)
            let source = try XCTUnwrap(RasterPreview.source(bytes), name)
            let raw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), name)
            let size = CGSize(width: 19, height: 15)
            let detail = try RasterPreview.original(bytes, source: source, size: size)
            guard case .region(.encoded(let encodedSource), _, _) = detail, encodedSource.codec == .png else {
                return XCTFail("Expected PNG scanlines for \(name)")
            }
            for rect in [CGRect(x: 0, y: 0, width: 19, height: 15),
                         CGRect(x: 3, y: 4, width: 7, height: 9),
                         CGRect(x: 15, y: 0, width: 4, height: 5)] {
                let patch = try await detail.render(rect)
                XCTAssertEqual(patch.rect, rect, name)
                let reference = try XCTUnwrap(raw.cropping(to: CGRect(x: rect.minX,
                    y: size.height - rect.maxY, width: rect.width, height: rect.height)), name)
                try assertRasterPixels(patch.image, match: reference, tolerance: 257, name: name)
            }
        }
    }

    func testTIFFRegionsAcrossStripsTilesPlanesColorAndByteOrder() async throws {
        for (name, encoded) in RasterRegionFixtures.tiff {
            let bytes = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), name)
            let source = try XCTUnwrap(RasterPreview.source(bytes), name)
            let raw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), name)
            let size = CGSize(width: raw.width, height: raw.height)
            let detail = try RasterPreview.original(bytes, source: source, size: size)
            if ["jpeg-compressed", "gray-4-white-zip", "gray-16-white-lzw", "rgba-8-associated-separate"].contains(name) {
                guard case .whole = detail else { return XCTFail("ImageIO-incompatible TIFF layout must retain its existing path: \(name)") }
                let whole = try await detail.render(CGRect(x: 3, y: 4, width: 7, height: 9))
                try assertRasterPixels(whole.image, match: raw, name: name)
                continue
            }
            guard case .region(.encoded(let encodedSource), _, _) = detail, encodedSource.codec == .tiff else {
                return XCTFail("Expected TIFF strip or tile decoding for \(name)")
            }
            for rect in [CGRect(origin: .zero, size: size),
                         CGRect(x: 3, y: 4, width: 7, height: 9),
                         CGRect(x: size.width - 4, y: 0, width: 4, height: 5),
                         CGRect(x: size.width / 2 - 4, y: size.height / 2 - 4, width: 8, height: 8).integral] {
                let patch = try await detail.render(rect)
                XCTAssertEqual(patch.rect, rect, name)
                let reference = try XCTUnwrap(raw.cropping(to: CGRect(x: rect.minX,
                    y: size.height - rect.maxY, width: rect.width, height: rect.height)), name)
                try assertRasterPixels(patch.image, match: reference, tolerance: 257, name: name)
            }
            XCTAssertEqual(bytes, Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), name)
        }
    }

    private func assertRasterPixels(_ actual: CGImage, match expected: CGImage,
                                    tolerance: Int = 0, name: String) throws {
        XCTAssertEqual(actual.width, expected.width, name)
        XCTAssertEqual(actual.height, expected.height, name)
        guard actual.width == expected.width, actual.height == expected.height else { return }
        func rendered(_ image: CGImage) throws -> [UInt16] {
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 16, bytesPerRow: image.width * 8, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let values = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt16.self)
            return Array(UnsafeBufferPointer(start: values, count: context.bytesPerRow * context.height / 2))
        }
        let errors = try zip(rendered(actual), rendered(expected)).map { abs(Int($0) - Int($1)) }
        XCTAssertLessThanOrEqual(errors.max() ?? 0, tolerance, name)
    }

    func testRealPNGRegionsKeepOnlyRequestedPixelsAndMatchNativeImageIO() async throws {
        try await assertRealRasterRegions(format: .png)
    }

    func testRealTIFFRegionsKeepOnlyRequestedPixelsAndMatchNativeImageIO() async throws {
        try await assertRealRasterRegions(format: .tiff)
    }

    private func assertRealRasterRegions(format: UTType) async throws {
        guard let sampleRoot = ProcessInfo.processInfo.environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        let sourceURL = URL(fileURLWithPath: sampleRoot).appending(path: "images/超清大图-6000x4000.jpg")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Large.\(format == .png ? "png" : "tiff")")
        try autoreleasepool {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(sourceURL as CFURL, nil))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, format.identifier as CFString, 1, nil))
            let options: [CFString: Any]? = format == .tiff
                ? [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] : nil
            CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary?)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let bytes = try Data(contentsOf: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        file.loadIfNeeded()
        try await waitFor { if case .loading = file.content { return false }; return true }
        guard case .image(let preview) = file.content else { return XCTFail("Expected a real large \(format)") }
        XCTAssertEqual(preview.pixelSize, CGSize(width: 6000, height: 4000))
        XCTAssertEqual(preview.poster.width, 4096)
        let request = try XCTUnwrap(file.originalImageRequest())
        let before = rasterMemory()
        let start = ContinuousClock.now
        let detail = try await request()
        guard case .region(.encoded(let encoded), _, _) = detail else {
            return XCTFail("Expected encoded regions for \(format)")
        }
        XCTAssertEqual(encoded.codec, format == .png ? .png : .tiff)
        let regions = [CGRect(x: 0, y: 3744, width: 256, height: 256),
                       CGRect(x: 2899, y: 1903, width: 256, height: 256),
                       CGRect(x: 5744, y: 0, width: 256, height: 256)]
        var patches: [RasterDetail.Patch] = []
        for rect in regions {
            let patch = try await detail.render(rect)
            XCTAssertEqual(patch.rect, rect)
            XCTAssertEqual(patch.image.width, 256)
            XCTAssertEqual(patch.image.height, 256)
            patches.append(patch)
        }
        let after = rasterMemory()
        print("\(format.identifier)_REGIONS resident/peak MiB: \(before) -> \(after), bytes=\(bytes.count), elapsed=\(start.duration(to: .now))")
        let inputMiB = Double(bytes.count) / 1_048_576
        // The versioned compressed file may be retained once; decoded memory must
        // not grow by the complete 24MP RGBA buffer for three small regions.
        XCTAssertLessThan(after.resident - before.resident, inputMiB + 48)
        XCTAssertLessThanOrEqual(after.peak, max(before.peak, before.resident + inputMiB + 48))
        // Reference decode occurs after the memory measurement, not before.
        let native = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let raw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(native, 0, nil))
        for (rect, patch) in zip(regions, patches) {
            let expected = try XCTUnwrap(raw.cropping(to: CGRect(x: rect.minX,
                y: CGFloat(raw.height) - rect.maxY, width: rect.width, height: rect.height)))
            try assertRasterPixels(patch.image, match: expected, name: "\(format) \(rect)")
        }
        let cancelled = Task.detached { try await detail.render(detail.bounds) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled original-pixel request must not publish an image")
        } catch is CancellationError { }
        // Cancellation is scoped to the request and cannot damage the versioned source.
        let next = try await detail.render(regions[1])
        try assertRasterPixels(next.image, match: patches[1].image, name: "After cancellation")
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testRealLargeJPEGRegionalPixelsDoNotKeepAFullRaster() async throws {
        guard let root = ProcessInfo.processInfo.environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        let url = URL(fileURLWithPath: root).appending(path: "images/超清大图-6000x4000.jpg")
        let bytes = try Data(contentsOf: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        file.loadIfNeeded()
        try await waitFor { if case .loading = file.content { return false }; return true }
        let request = try XCTUnwrap(file.originalImageRequest())
        let baseline = rasterMemory()
        let detail = try await request()
        XCTAssertEqual(detail.bounds.size, CGSize(width: 6000, height: 4000))
        var last: RasterDetail.Patch?
        for rect in [CGRect(x: 384, y: 64, width: 256, height: 256),
                     CGRect(x: 2899, y: 1903, width: 256, height: 256),
                     CGRect(x: 5744, y: 3744, width: 256, height: 256)] {
            let patch = try await detail.render(rect)
            XCTAssertEqual(patch.rect, rect)
            XCTAssertEqual(patch.image.width, 256)
            XCTAssertEqual(patch.image.height, 256)
            let bitmap = NSBitmapImageRep(cgImage: patch.image)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: 127, y: 191)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(pixel.redComponent + pixel.greenComponent + pixel.blueComponent, 0.1)
            last = patch
        }
        withExtendedLifetime(last) {
            let after = rasterMemory()
            print("Regional JPEG resident/peak MiB: \(baseline) → \(after)")
            XCTAssertLessThan(after.resident - baseline.resident, 48)
            XCTAssertLessThanOrEqual(after.peak, max(baseline.peak, baseline.resident + 48))
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testLongFilteredAnnotationSessionsRetireDecodedPixels() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BAILEY_IMAGE_LONG_SESSION"] == "1",
              let root = environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_LONG_SESSION=1 and BAILEY_IMAGE_ACCEPTANCE_ROOT")
        }
        let source = URL(fileURLWithPath: root).appending(path: "images/超清大图-6000x4000.jpg")
        let original = try Data(contentsOf: source)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Annotated large source.jpg")
        try original.write(to: url)
        let project = Project(customDirectory: folder.path, layout: .init())
        defer { project.terminateAll() }
        let before = rasterMemory()
        let beforeCPU = cpuSeconds()
        let started = ContinuousClock.now
        let cycles = 300
        var closedRSS: [Double] = []
        var closedFootprint: [Double] = []
        var renderDurations: [Duration] = []
        for cycle in 1...cycles {
            weak var retiredFile: FileTab?
            weak var retiredPoster: CGImage?
            weak var retiredPatch: CGImage?
            weak var retiredComposite: CGImage?
            weak var retiredDocument: ImageAnnotationDocument?
            do {
                project.openLocalFile(url.path)
                let pane = try XCTUnwrap(project.selectedTab)
                guard case .file(let file) = pane.content else { return XCTFail("Expected an image file tab") }
                retiredFile = file
                file.loadIfNeeded()
                try await waitFor { if case .loading = file.content { return false }; return true }
                guard case .image(let preview) = file.content else { return XCTFail("Cannot preview large raster") }
                retiredPoster = preview.poster
                let document = try XCTUnwrap(file.imageAnnotations)
                retiredDocument = document
                let request = try XCTUnwrap(file.originalImageRequest())
                let detail = try await request()
                let x = CGFloat(100 + (cycle * 91) % 4800)
                let y = CGFloat(100 + (cycle * 67) % 2800)
                let region = CGRect(x: x, y: y, width: 640, height: 360)
                document.begin()
                document.tool = .rectangle
                document.commitGesture(from: CGPoint(x: x + 20, y: y + 20), to: CGPoint(x: x + 140, y: y + 140))
                document.tool = cycle.isMultiple(of: 2) ? .blur : .pixelate
                document.commitGesture(from: CGPoint(x: x + 200, y: y + 20), to: CGPoint(x: x + 460, y: y + 280))
                let patch = try await detail.render(region)
                retiredPatch = patch.image
                let poster = RasterDetail.Patch(image: preview.poster, rect: detail.bounds)
                let start = ContinuousClock.now
                let filtered = try await ImageAnnotationDrawing.preview(document.state, poster: poster, detail: patch,
                    region: region, scale: 1, original: detail)
                renderDurations.append(start.duration(to: .now))
                retiredComposite = filtered.image
                XCTAssertEqual(filtered.rect, region)
                XCTAssertEqual(filtered.image.width, 640)
                XCTAssertEqual(filtered.image.height, 360)
                try autoreleasepool {
                    let bitmap = NSBitmapImageRep(cgImage: filtered.image)
                    let color = try XCTUnwrap(bitmap.colorAt(x: 20, y: 300)?.usingColorSpace(.sRGB))
                    XCTAssertGreaterThan(color.redComponent - color.greenComponent, 0.35)
                }
                document.cancel()
                XCTAssertFalse(file.isDirty)
                XCTAssertTrue(document.state.layers.isEmpty)
                project.close(pane)
                XCTAssertTrue(project.tabs.isEmpty)
                XCTAssertNil(file.imageAnnotations)
            }
            try await waitFor("Annotation document and rendered images retire on close") {
                retiredFile == nil && retiredPoster == nil && retiredPatch == nil && retiredComposite == nil && retiredDocument == nil
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: ImageAnnotationSidecar.path(for: url.path)))
            if cycle.isMultiple(of: 10) {
                let memory = rasterMemory()
                closedRSS.append(memory.resident)
                closedFootprint.append(memory.footprint)
            }
        }
        let durations = renderDurations.sorted()
        print("ANNOTATION_SESSION cycles=\(cycles) elapsed=\(started.duration(to: .now)) cpu_s=\(cpuSeconds() - beforeCPU) median_render=\(durations[cycles / 2 - 1]) p95_render=\(durations[cycles * 95 / 100 - 1]) memory_before=\(before) memory_after=\(rasterMemory()) closed_rss=\(closedRSS) closed_footprint=\(closedFootprint)")
        // ImageIO may retain purgeable decoded pages in RSS long after every
        // CGImage has been released. The kernel's physical footprint measures
        // memory actually charged to this process, not those reclaimable pages.
        let warmed = try XCTUnwrap(closedFootprint.dropFirst(5).prefix(5).max())
        let late = try XCTUnwrap(closedFootprint.suffix(5).max())
        XCTAssertLessThan(late - warmed, 64, "Repeated close must not accumulate charged physical memory")
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testHundredRealRasterPreviewsRetireDecodedPixels() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BAILEY_IMAGE_LONG_SESSION"] == "1",
              let root = environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_LONG_SESSION=1 and BAILEY_IMAGE_ACCEPTANCE_ROOT")
        }
        let images = URL(fileURLWithPath: root).appending(path: "images")
        var fixtures = try ["超清大图-6000x4000.jpg", "极宽图.png", "动画-34帧.gif"].map { name in
            let url = images.appending(path: name)
            return (url: url, bytes: try Data(contentsOf: url))
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tiffURL = folder.appending(path: "Large source.tiff")
        try autoreleasepool {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(fixtures[0].url as CFURL, nil))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(tiffURL as CFURL, UTType.tiff.identifier as CFString, 1, nil))
            let options = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]]
            CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        fixtures.append((url: tiffURL, bytes: try Data(contentsOf: tiffURL)))
        let project = Project(customDirectory: "/fixture/Repeated raster previews", layout: .init())
        defer { project.terminateAll() }
        let beforeCPU = cpuSeconds()
        let before = rasterMemory()
        let started = ContinuousClock.now
        var closedRSS: [Double] = []
        var firstPixels: [Duration] = []
        var completedByFormat: [String: Int] = [:]
        for cycle in 1...100 {
            let fixture = fixtures[(cycle - 1) % fixtures.count]
            let format = fixture.url.pathExtension
            let url = folder.appending(path: "Raster \(cycle).\(format)")
            try FileManager.default.copyItem(at: fixture.url, to: url)
            let openTime = ContinuousClock.now
            weak var retiredPoster: CGImage?
            weak var retiredDetail: CGImage?
            weak var retiredSource: CGImage?
            do {
                project.openLocalFile(url.path)
                let pane = try XCTUnwrap(project.selectedTab)
                guard case .file(let file) = pane.content else { return XCTFail("Expected the file tab") }
                file.loadIfNeeded()
                try await waitFor { if case .loading = file.content { return false }; return true }
                guard case .image(let preview) = file.content else { return XCTFail("Cannot preview \(format)") }
                retiredPoster = preview.poster
                if format == "gif" {
                    let request = try XCTUnwrap(file.gifFramesRequest())
                    let frames = try await request()
                    XCTAssertEqual(frames.count, 34)
                    let last = try await frames.read(33)
                    let renderer = NSBitmapImageRep(cgImage: last.image)
                    XCTAssertGreaterThan(try XCTUnwrap(renderer.colorAt(x: 200, y: 90)).alphaComponent, 0.9)
                    retiredDetail = last.image
                } else {
                    let request = try XCTUnwrap(file.originalImageRequest())
                    let detail = try await request()
                    let requestRect = CGRect(x: detail.bounds.midX, y: detail.bounds.midY, width: 256, height: 80)
                    let patch = try await detail.render(requestRect)
                    switch detail {
                    case .region(let source, _, _):
                        XCTAssertEqual(patch.rect, requestRect)
                        switch source {
                        case .native(let original):
                            XCTAssertEqual(format, "jpg")
                            retiredSource = original
                        case .encoded(let encoded):
                            XCTAssertTrue(["png", "tiff"].contains(format))
                            XCTAssertEqual(encoded.codec, format == "png" ? .png : .tiff)
                        }
                    case .whole:
                        return XCTFail("Large JPEG, PNG and TIFF must keep only requested detail pixels")
                    }
                    let renderer = NSBitmapImageRep(cgImage: patch.image)
                    XCTAssertNotNil(renderer.colorAt(x: patch.image.width / 2, y: patch.image.height / 2))
                    retiredDetail = patch.image
                }
                firstPixels.append(openTime.duration(to: .now))
                project.close(pane)
                XCTAssertTrue(project.tabs.isEmpty)
                XCTAssertNil(file.gifPlayback)
                XCTAssertNil(file.originalImageRequest())
            }
            try await waitFor("Decoded images must retire after closing \(url.lastPathComponent)") {
                retiredPoster == nil && retiredDetail == nil && retiredSource == nil
            }
            XCTAssertEqual(try Data(contentsOf: url), fixture.bytes)
            try FileManager.default.removeItem(at: url)
            completedByFormat[format, default: 0] += 1
            if cycle.isMultiple(of: 10) { closedRSS.append(residentMiB()) }
        }
        let durations = firstPixels.sorted()
        let after = rasterMemory()
        print("RASTER_SESSION files=\(completedByFormat) elapsed=\(started.duration(to: .now)) cpu_s=\(cpuSeconds() - beforeCPU) median_first_pixels=\(durations[49]) p95_first_pixels=\(durations[94]) rss_before=\(before) rss_after=\(after) closed_rss=\(closedRSS)")
        let warmed = try XCTUnwrap(closedRSS.prefix(5).max())
        let late = try XCTUnwrap(closedRSS.suffix(5).max())
        XCTAssertLessThan(late - warmed, 64, "Repeated closes must not accumulate per-image buffers")
        XCTAssertEqual(completedByFormat, ["jpg": 25, "png": 25, "gif": 25, "tiff": 25])
        for fixture in fixtures { XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bytes) }
    }

    func testNativeSVGReplayDoesNotHoldQueuedTabSwitchAndClose() async throws {
        let commands = String(repeating: "L350 230L351 231", count: 89_000)
        let dense = Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="1400" height="620">
              <rect width="1400" height="620" fill="white"/>
              <path d="M0 0\(commands)L1400 620" fill="none" stroke="navy"/>
            </svg>
            """.utf8)
        var samples: [(String, Data)] = [("bounded-dense-path", dense)]
        if let root = ProcessInfo.processInfo.environment["BAILEY_SHALE_SVG_ROOT"] {
            let path = URL(fileURLWithPath: root)
                .appending(path: "Wang2023/原图/Fig10e.svg")
            samples.insert(("research-Fig10e", try Data(contentsOf: path)), at: 0)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let neighborURL = directory.appending(path: "neighbor.txt")
        try Data("Keep working here.".utf8).write(to: neighborURL)

        for (label, original) in samples {
            let url = directory.appending(path: label + ".svg")
            try original.write(to: url)
            let project = Project(customDirectory: directory.path, layout: .init())
            project.openLocalFile(neighborURL.path)
            let neighbor = try XCTUnwrap(project.selectedTab)
            project.openLocalFile(url.path)
            let pane = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = pane.content else { return XCTFail("Expected the actual SVG file") }
            defer { project.terminateAll() }
            try await file.waitForText()
            await file.showSVGPreview(request: file.textPreviewRequestID)
            let drawing = try XCTUnwrap(file.svgPreview?.drawing)

            let window = NSWindow(contentRect: CGRect(x: -1800, y: -1800, width: 860, height: 560),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let scroll = SVGPreviewScrollView()
            window.contentView = scroll
            window.orderBack(nil)
            defer { scroll.clear(); window.contentView = nil; window.close() }
            scroll.install(drawing.artwork.image, request: drawing.request)
            scroll.setOutputTarget(file, request: drawing.request)
            scroll.layoutSubtreeIfNeeded()
            let started = ContinuousClock.now
            let delay = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    let elapsed = started.duration(to: .now)
                    project.selectTab(neighbor.id)
                    XCTAssertEqual(project.selectedTabID, neighbor.id)
                    project.close(pane)
                    XCTAssertEqual(project.tabs.map(\.id), [neighbor.id])
                    continuation.resume(returning: elapsed)
                }
                scroll.setZoom(2.75, at: CGPoint(x: drawing.artwork.image.size.width / 2,
                                                 y: drawing.artwork.image.size.height / 2))
                scroll.layoutSubtreeIfNeeded()
                if let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) {
                    scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
                }
            }
            print("SVG_VIEWPORT_EVENT|\(label)|bytes=\(original.count)|delay=\(delay)")
            XCTAssertTrue(scroll.documentView?.subviews.isEmpty == true,
                          "True close must retire the native canvas even while the test retains its AppKit view")
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testClosingSVGWhilePixelsAreHeldCannotPublishIntoReopenedViewport() async throws {
        actor Gate {
            private var continuations: [CheckedContinuation<Void, Never>] = []
            private(set) var requests: [SVGArtwork.Viewport] = []
            private var released = false
            func hold(_ viewport: SVGArtwork.Viewport) async {
                requests.append(viewport)
                if !released {
                    await withCheckedContinuation { continuations.append($0) }
                }
            }
            func release() {
                released = true
                let waiting = continuations
                continuations.removeAll()
                for continuation in waiting { continuation.resume() }
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let slowURL = directory.appendingPathComponent("Pending.svg")
        let nextURL = directory.appendingPathComponent("Next.svg")
        func bytes(width: Int, color: String) -> Data {
            Data("""
                <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="160">
                  <rect width="\(width)" height="160" fill="\(color)"/>
                </svg>
                """.utf8)
        }
        let initial = bytes(width: 180, color: "#ff0000")
        let next = bytes(width: 240, color: "#00ff00")
        try initial.write(to: slowURL)
        try next.write(to: nextURL)
        let project = Project(customDirectory: directory.path, layout: .init())
        defer { project.terminateAll() }
        project.openLocalFile(nextURL.path)
        let neighbor = try XCTUnwrap(project.selectedTab)
        project.openLocalFile(slowURL.path)
        let pane = try XCTUnwrap(project.selectedTab)
        guard case .file(let slowFile) = pane.content, case .file(let nextFile) = neighbor.content else {
            return XCTFail("Expected actual file tabs")
        }
        func prepare(_ file: FileTab) async throws -> SVGPreviewSnapshot.Drawing {
            try await file.waitForText()
            await file.showSVGPreview(request: file.textPreviewRequestID)
            return try XCTUnwrap(file.svgPreview?.drawing)
        }
        let original = try await prepare(slowFile)
        let staleImage = try solidRaster(size: CGSize(width: 12, height: 12), color: .red)
        let gate = Gate()
        defer { Task { await gate.release() } }
        let scroll = SVGPreviewScrollView { svg, viewport in
            if svg.size.width == 180 {
                // Deliberately returns old pixels even after cancellation, as
                // a drawing backend can finish a noninterruptible call.
                await gate.hold(viewport)
                return staleImage
            }
            return try await SVGArtwork.ViewportRenderer.shared.render(svg, viewport: viewport)
        }
        let window = NSWindow(contentRect: CGRect(x: -1800, y: -1800, width: 480, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { scroll.clear(); window.close() }
        window.contentView = scroll
        window.orderBack(nil)
        scroll.install(original.artwork.image, request: original.request)
        scroll.setOutputTarget(slowFile, request: original.request)
        scroll.layoutSubtreeIfNeeded()
        weak var oldCanvas = scroll.documentView?.subviews.first

        func waitForProducer(_ count: Int, mountedFrom: Int = 0) async throws -> Int {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await gate.requests.count < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let requests = await gate.requests
            XCTAssertGreaterThanOrEqual(requests.count, count)
            let mount = requests.dropFirst(mountedFrom)
            XCTAssertFalse(zip(mount, mount.dropFirst()).contains { $0.coversSamePixels(as: $1) },
                           "Equivalent backing pixels must not schedule another render while mounted")
            return requests.count
        }
        let beforeZoom = try await waitForProducer(1)
        let first = try XCTUnwrap(scroll.viewportWork)
        for _ in 0..<12 { scroll.reflectScrolledClipView(scroll.contentView) }
        // A new zoom can supersede the held render without waiting for it.
        scroll.setZoom(2.75, at: CGPoint(x: 90, y: 80))
        scroll.layoutSubtreeIfNeeded()
        _ = try await waitForProducer(beforeZoom + 1)
        let second = try XCTUnwrap(scroll.viewportWork)
        XCTAssertTrue(first.isCancelled)
        project.selectTab(neighbor.id)
        window.contentView = NSView() // Dock's replaced view leaves its native window.
        XCTAssertEqual(project.selectedTabID, neighbor.id)
        XCTAssertTrue(second.isCancelled, "Unmount must cancel display work even while the file stays open")
        XCTAssertNil(scroll.viewportWork)

        let beforeRemount = await gate.requests.count
        project.selectTab(pane.id)
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        _ = try await waitForProducer(beforeRemount + 1, mountedFrom: beforeRemount)
        let reopened = try XCTUnwrap(scroll.viewportWork)
        project.close(pane)
        XCTAssertEqual(project.tabs.map(\.id), [neighbor.id])
        XCTAssertTrue(reopened.isCancelled)
        XCTAssertNil(scroll.viewportWork)
        XCTAssertEqual(scroll.documentView?.subviews.count, 0,
                       "A real close removes the old canvas without waiting for the worker")

        let newest = try await prepare(nextFile)
        scroll.install(newest.artwork.image, request: newest.request)
        scroll.setOutputTarget(nextFile, request: newest.request)
        scroll.layoutSubtreeIfNeeded()
        scroll.fit()
        scroll.layoutSubtreeIfNeeded()
        func paintsGreen() -> Bool {
            scroll.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { return false }
            scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
            return samplesPrimaryColors(bitmap).green
        }
        try await waitFor("A new SVG must publish while older test producers remain held") { paintsGreen() }
        let newCanvas = try XCTUnwrap(scroll.documentView?.subviews.first)
        scroll.setZoom(2, at: CGPoint(x: 120, y: 80))
        scroll.setZoom(4, at: CGPoint(x: 120, y: 80))
        let newestZoom = try XCTUnwrap(scroll.viewportWork)
        await newestZoom.value
        XCTAssertTrue(paintsGreen(), "Rapid zoom must publish the newest actual artwork, even while older requests remain held")
        XCTAssertNil(oldCanvas, "Strongly held retired jobs must not keep their old view alive")
        await gate.release()
        await first.value
        await second.value
        await reopened.value
        XCTAssertTrue(scroll.documentView?.subviews.first === newCanvas)
        XCTAssertTrue(paintsGreen(), "Late red pixels must not replace the current green scene")
        XCTAssertEqual(try Data(contentsOf: slowURL), initial)
        XCTAssertEqual(try Data(contentsOf: nextURL), next)
    }

    func testFailedSVGRasterCanRetryAtTheSameViewportOnNewDemand() async throws {
        actor Renderer {
            private(set) var failed = false
            private weak var image: CGImage?
            var hasImage: Bool { image != nil }
            func render(_ artwork: SVGArtwork.Vector, viewport: SVGArtwork.Viewport) async throws -> CGImage {
                if !failed {
                    failed = true
                    throw CocoaError(.fileReadCorruptFile)
                }
                let output = try await SVGArtwork.ViewportRenderer.shared.render(artwork.image, viewport: viewport)
                image = output
                return output
            }
        }

        let data = Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="120" height="100">
              <rect width="120" height="100" fill="#00ff00"/>
            </svg>
            """.utf8)
        let artwork = try SVGArtwork.viewport(data)
        let renderer = Renderer()
        let scroll = SVGPreviewScrollView { _, viewport in
            try await renderer.render(artwork, viewport: viewport)
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.orderBack(nil)
        defer { scroll.clear(); window.close() }
        scroll.layoutSubtreeIfNeeded()
        scroll.install(artwork.image, request: "retry")
        let failed = try XCTUnwrap(scroll.viewportWork)
        await failed.value
        let didFail = await renderer.failed
        XCTAssertTrue(didFail)
        XCTAssertNil(scroll.viewportWork, "A renderer failure must not schedule its own retry")

        scroll.reflectScrolledClipView(scroll.contentView)
        let retried = try XCTUnwrap(scroll.viewportWork, "A fresh demand for the same geometry can retry")
        await retried.value
        try await waitFor("Successful retry must display the newest actual SVG") {
            window.displayIfNeeded()
            guard let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { return false }
            scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
            return samplesPrimaryColors(bitmap).green
        }
        let presented = await renderer.hasImage
        XCTAssertTrue(presented, "The current viewport owns its rendered frame")
        scroll.clear()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await renderer.hasImage, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let retained = await renderer.hasImage
        XCTAssertFalse(retained, "Clearing the viewport must release its native frame even while the scroll view survives")
    }

    func testHundredRealResearchSVGPreviewsRetireNativeCanvases() async throws {
        guard let root = ProcessInfo.processInfo.environment["BAILEY_SVG_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_SVG_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        let original = URL(fileURLWithPath: root).appending(path: "graphics/复杂科研图.svg")
        let bytes = try Data(contentsOf: original)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: original.lastPathComponent)
        try bytes.write(to: path)
        let project = Project(customDirectory: folder.path, layout: .init())
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 360),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { project.terminateAll(); window.close() }

        // Sample drawn pixels without scanning tens of thousands of NSColors
        // on the UI thread if a valid image has not appeared yet.
        func paintsResearchGeometry(_ scroll: SVGPreviewScrollView) -> Bool {
            autoreleasepool {
                window.displayIfNeeded()
                guard let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { return false }
                scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
                guard let image = bitmap.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let pixels = CGContext(data: nil, width: image.width, height: image.height,
                        bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let rgba = pixels.data?.assumingMemoryBound(to: UInt8.self) else { return false }
                pixels.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                var background = false
                var axis = false
                for y in stride(from: image.height / 4, to: image.height * 3 / 4, by: 8) {
                    for x in 0..<image.width {
                        let pixel = rgba + y * pixels.bytesPerRow + x * 4
                        guard pixel[3] > 242 else { continue }
                        background = background || (pixel[0] > 229 && pixel[1] > 229 && pixel[2] > 229)
                        axis = axis || (pixel[0] < 115 && pixel[1] < 140 && Int(pixel[2]) - Int(pixel[0]) > 17)
                        if background && axis { return true }
                    }
                }
                return false
            }
        }

        let before = rasterMemory()
        let beforeCPU = cpuSeconds()
        let started = ContinuousClock.now
        var closedRSS: [Double] = []
        var firstPixels: [Duration] = []
        for cycle in 0..<100 {
            let appearance: NSAppearance.Name = cycle.isMultiple(of: 2) ? .aqua : .darkAqua
            let size = cycle % 4 < 2 ? CGSize(width: 480, height: 360) : CGSize(width: 780, height: 510)
            window.appearance = NSAppearance(named: appearance)
            let opened = ContinuousClock.now
            weak var retiredDrawing: NSView?
            do {
                project.openLocalFile(path.path)
                let pane = try XCTUnwrap(project.selectedTab)
                guard case .file(let file) = pane.content else { return XCTFail("Expected a real SVG file tab") }
                try await file.waitForText()
                let host = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
                host.sizingOptions = []
                window.contentView = host
                window.setContentSize(size)
                try await waitFor("Mount the real research SVG at cycle \(cycle)") {
                    host.layoutSubtreeIfNeeded()
                    return previewScroll(in: host)?.documentView?.subviews.first?.frame.size
                        == CGSize(width: 1400, height: 620)
                }
                let scroll = try XCTUnwrap(previewScroll(in: host) as? SVGPreviewScrollView)
                XCTAssertEqual(host.bounds.width, size.width, accuracy: 1)
                XCTAssertEqual(host.bounds.height, size.height, accuracy: 1)
                XCTAssertEqual(scroll.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance)
                retiredDrawing = try XCTUnwrap(scroll.documentView?.subviews.first)
                try await waitFor("Paint the research geometry at fit, cycle \(cycle)") {
                    paintsResearchGeometry(scroll)
                }
                firstPixels.append(opened.duration(to: .now))

                for scale: CGFloat in [1, 4] {
                    scroll.setZoom(scale, at: CGPoint(x: 170, y: 310))
                    scroll.layoutSubtreeIfNeeded()
                    let visible = scroll.contentView.bounds
                    scroll.contentView.scroll(to: CGPoint(x: max(0, 170 - visible.width / 2),
                                                          y: max(0, 310 - visible.height / 2)))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    XCTAssertEqual(scroll.pixelScale, scale, accuracy: 0.001)
                    try await waitFor("Paint the native research geometry at \(scale)x, cycle \(cycle)") {
                        paintsResearchGeometry(scroll)
                    }
                }

                project.close(pane)
                XCTAssertTrue(project.tabs.isEmpty)
                try await waitFor("Closing the SVG removes its actual drawing, cycle \(cycle)") {
                    previewScroll(in: host) == nil && scroll.documentView?.subviews.isEmpty == true
                }
                window.contentView = nil
            }
            try await waitFor("Release the retired research drawing, cycle \(cycle)") { retiredDrawing == nil }
            XCTAssertEqual(try Data(contentsOf: path), bytes)
            if (cycle + 1).isMultiple(of: 10) { closedRSS.append(residentMiB()) }
        }
        let durations = firstPixels.sorted()
        print("SVG_RESEARCH_SESSION count=100 elapsed=\(started.duration(to: .now)) cpu_s=\(cpuSeconds() - beforeCPU) median_first_pixels=\(durations[49]) p95_first_pixels=\(durations[94]) rss_before=\(before) rss_after=\(rasterMemory()) closed_rss=\(closedRSS)")
        let warmed = try XCTUnwrap(closedRSS.prefix(5).max())
        let late = try XCTUnwrap(closedRSS.suffix(5).max())
        XCTAssertLessThan(late - warmed, 64, "Retired SVG canvases must not accumulate per-file drawing buffers")
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    private func solidRaster(size: CGSize, color: NSColor) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        return try XCTUnwrap(context.makeImage())
    }

    private func cpuSeconds() -> Double {
        var usage = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    private func residentMiB() -> Double {
        rasterMemory().resident
    }

    private func rasterMemory() -> (resident: Double, peak: Double, footprint: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return (Double(info.resident_size) / 1_048_576, Double(info.resident_size_peak) / 1_048_576,
                Double(info.phys_footprint) / 1_048_576)
    }

    private func makeLongGIF(width: Int = 24, height: Int = 24, count: Int = 34) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(rect)
        let red = try XCTUnwrap(canvas.makeImage())
        canvas.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        canvas.fill(rect)
        let green = try XCTUnwrap(canvas.makeImage())
        let bytes = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.gif.identifier as CFString, count, nil))
        for index in 0..<count {
            let last = index == count - 1
            CGImageDestinationAddImage(encoder, last ? green : red, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: last ? 0.4 : 0.04],
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }

    private func startGIF(in host: NSView, file: FileTab) async throws -> PreviewScrollView {
        let automaticallyPlays = AccessibilitySettings.animatedImagesEnabled
        let pauseTitle = String(localized: "Pause Animation", table: "Editor")
        let resumeTitle = String(localized: "Resume Animation", table: "Editor")
        try await waitFor("Native GIF menu reflects the system animation preference") {
            previewScroll(in: host)?.menu?.item(withTitle: automaticallyPlays ? pauseTitle : resumeTitle) != nil
        }
        let scroll = try XCTUnwrap(previewScroll(in: host))
        if !automaticallyPlays {
            XCTAssertNil(file.gifPlayback?.image, "Disabled automatic playback keeps the poster")
            let resume = try XCTUnwrap(scroll.menu?.item(withTitle: resumeTitle))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(resume.action), to: resume.target, from: resume))
        }
        try await waitFor("Native GIF starts playing actual frames") {
            scroll.menu?.item(withTitle: pauseTitle) != nil && file.gifPlayback?.image != nil
        }
        return scroll
    }

    private func previewScroll(in view: NSView) -> PreviewScrollView? {
        (view as? PreviewScrollView) ?? view.subviews.lazy.compactMap { self.previewScroll(in: $0) }.first
    }

    private func isGreen(_ scroll: PreviewScrollView) -> Bool {
        renderedBitmap(scroll).map { isGreen($0) } ?? false
    }

    private func renderedBitmap(_ scroll: PreviewScrollView, region: CGRect? = nil) -> NSBitmapImageRep? {
        guard let canvas = scroll.documentView else { return nil }
        let rect = region ?? canvas.bounds
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(rect.width),
                                            pixelsHigh: Int(rect.height), bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.translateBy(x: -rect.minX, y: -rect.minY)
        canvas.draw(rect)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private func samplesPrimaryColors(_ bitmap: NSBitmapImageRep) -> (red: Bool, green: Bool) {
        autoreleasepool {
            var red = false, green = false
            // Wide-gamut AppKit snapshots need not represent a saturated
            // source color as a zero in every other channel.
            for y in stride(from: 2, to: bitmap.pixelsHigh, by: 5) {
                for x in stride(from: 2, to: bitmap.pixelsWide, by: 5) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.9 else { continue }
                    red = red || (color.redComponent > 0.7 &&
                                  color.redComponent - max(color.greenComponent, color.blueComponent) > 0.35)
                    green = green || (color.greenComponent > 0.7 &&
                                      color.greenComponent - max(color.redComponent, color.blueComponent) > 0.35)
                    if red && green { return (true, true) }
                }
            }
            return (red, green)
        }
    }

    private func isGreen(_ bitmap: NSBitmapImageRep) -> Bool {
        guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
            .usingColorSpace(.sRGB) else { return false }
        return color.greenComponent > 0.7 && color.redComponent < 0.25
    }

    private func waitFor(_ message: String = "Wait for image state",
                         file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message, file: file, line: line)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func testFitContainsExtremeAspectRatiosBelowManualZoomMinimum() {
        let viewport = CGRect(x: 0, y: 0, width: 480, height: 360)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        for size in [CGSize(width: 40_000, height: 400), CGSize(width: 400, height: 40_000)] {
            let scroll = PreviewScrollView(frame: viewport)
            scroll.documentView = NSView(frame: CGRect(origin: .zero, size: size))
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            scroll.fit()
            let fitted = scroll.pixelScale
            XCTAssertLessThan(fitted, 0.1, "Fit must allow the entire image even below the manual zoom floor")
            let visible = scroll.documentVisibleRect
            XCTAssertGreaterThanOrEqual(visible.width + 1, size.width)
            XCTAssertGreaterThanOrEqual(visible.height + 1, size.height)
            scroll.zoomOut()
            XCTAssertEqual(scroll.pixelScale, fitted, accuracy: 0.001, "Zoom out must not enlarge a fitted image")
            scroll.zoomIn()
            XCTAssertEqual(scroll.pixelScale, 0.1, accuracy: 0.001)
            scroll.fit()
            XCTAssertEqual(scroll.pixelScale, fitted, accuracy: 0.001)
        }
        withExtendedLifetime(window) {}
    }

    func testMountedRasterAndSVGAccessibilityZoomActionsUseTheSameViewport() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let svg = Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="1200" height="900">
              <rect width="1200" height="900" fill="blue"/>
              <circle cx="300" cy="350" r="80" fill="white"/>
            </svg>
            """.utf8)
        let raster = try makeLongGIF(width: 1200, height: 900, count: 2)
        let viewport = CGRect(x: -2000, y: -2000, width: 400, height: 320)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderBack(nil)
        for (name, bytes, identifier) in [
            ("Raster.gif", raster, "bailey.image.inspector"),
            ("Vector.svg", svg, "bailey.svg.preview"),
        ] {
            let url = directory.appending(path: name)
            try bytes.write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            defer { file.retireContent() }
            func mount() async throws -> PreviewScrollView {
                let host = NSHostingView(rootView: FileViewerView(file: file))
                window.contentView = host
                try await waitFor("Mount the actual graphic viewport") {
                    host.layoutSubtreeIfNeeded()
                    return previewScroll(in: host)?.documentView?.frame.size == CGSize(width: 1200, height: 900)
                }
                host.layoutSubtreeIfNeeded()
                return try XCTUnwrap(previewScroll(in: host))
            }
            let view = try await mount()
            XCTAssertEqual(view.accessibilityIdentifier(), identifier)
            if name.hasSuffix(".gif") {
                XCTAssertNil(file.annotationViewport)
                let playback = try XCTUnwrap(file.gifPlayback)
                if !playback.isPaused(automaticallyPlays: true) {
                    playback.togglePause(automaticallyPlays: true)
                }
                let resume = String(localized: "Resume Animation", table: "Editor")
                try await waitFor("Publish the native GIF playback action") {
                    view.accessibilityCustomActions()?.last?.name == resume
                }
            }
            let label = name.hasSuffix(".svg")
                ? String(localized: "SVG preview", table: "Editor")
                : String(localized: "Image preview", table: "Editor")
            func assertAccessibleZoom(_ view: PreviewScrollView, _ value: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
                XCTAssertEqual(view.accessibilityLabel(), String(localized: "\(label), \(value)", table: "Editor"),
                               file: file, line: line)
                XCTAssertEqual(view.accessibilityValue() as? String, value, file: file, line: line)
            }
            assertAccessibleZoom(view, String(localized: "Fit", table: "Editor"))
            let actions = try XCTUnwrap(view.accessibilityCustomActions())
            let fit = String(localized: "Fit", table: "Editor")
            let zoomIn = String(localized: "Zoom in", table: "Editor")
            let zoomOut = String(localized: "Zoom out", table: "Editor")
            var expectedActions = [fit, "100%", zoomIn, zoomOut]
            if name.hasSuffix(".svg") {
                expectedActions += [String(localized: "Copy PNG…", table: "Editor"),
                                    String(localized: "Export PNG…", table: "Editor")]
            } else {
                expectedActions += [String(localized: "Resume Animation", table: "Editor")]
            }
            XCTAssertEqual(actions.map(\.name), expectedActions)
            XCTAssertEqual(actions.map(\.name), view.menu?.items.map(\.title))
            func perform(_ name: String) throws {
                let action = try XCTUnwrap(actions.first { $0.name == name })
                let handler = try XCTUnwrap(action.handler)
                XCTAssertTrue(handler(), name)
            }
            let fitted = view.pixelScale
            XCTAssertLessThan(fitted, 1)
            try perform("100%")
            XCTAssertEqual(view.pixelScale, 1, accuracy: 0.001)
            assertAccessibleZoom(view, 1.0.formatted(.percent.precision(.fractionLength(0))))
            try perform(zoomIn)
            XCTAssertEqual(view.pixelScale, 1.25, accuracy: 0.001)
            assertAccessibleZoom(view, 1.25.formatted(.percent.precision(.fractionLength(0))))
            try perform(zoomOut)
            XCTAssertEqual(view.pixelScale, 1, accuracy: 0.001)
            assertAccessibleZoom(view, 1.0.formatted(.percent.precision(.fractionLength(0))))
            try perform(fit)
            XCTAssertEqual(view.pixelScale, fitted, accuracy: 0.001)
            assertAccessibleZoom(view, fit)
            XCTAssertNil(file.graphicViewportPosition)
            try perform("100%")
            try perform(zoomIn)
            let position = try XCTUnwrap(file.graphicViewportPosition)
            XCTAssertEqual(position.pixelScale, 1.25, accuracy: 0.001)
            window.contentView = NSView()
            let remounted = try await mount()
            XCTAssertFalse(remounted === view)
            XCTAssertEqual(remounted.pixelScale, 1.25, accuracy: 0.001)
            assertAccessibleZoom(remounted, 1.25.formatted(.percent.precision(.fractionLength(0))))
            XCTAssertEqual(remounted.contentView.bounds.midX, position.center.x, accuracy: 2)
            XCTAssertEqual(remounted.contentView.bounds.midY, position.center.y, accuracy: 2)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            file.retireContent()
            window.contentView = NSView()
        }
    }

    func testCanvasPointerTracksPanAvailabilityWithoutChangingZoomOrDrag() throws {
        let previousCursor = NSCursor.current
        defer { previousCursor.set() }
        for vector in [false, true] {
            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 480, height: 360),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let scroll: PreviewScrollView = vector ? SVGPreviewScrollView() : PreviewScrollView(frame: .zero)
            if !vector { scroll.documentView = PreviewCanvasView() }
            let canvas = try XCTUnwrap(scroll.documentView)
            canvas.setFrameSize(CGSize(width: 1200, height: 900))
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                let clip = scroll.contentView.bounds
                return try XCTUnwrap(NSEvent.mouseEvent(with: type,
                    location: scroll.contentView.convert(CGPoint(x: clip.midX, y: clip.midY), to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            func assertPointer(_ expected: NSCursor) throws {
                NSCursor.crosshair.set()
                canvas.cursorUpdate(with: try event(.mouseMoved))
                XCTAssertEqual(NSCursor.current, expected,
                    "vector=\(vector), document=\(canvas.frame.size), visible=\(scroll.contentView.bounds.size), scale=\(scroll.pixelScale)")
            }
            scroll.fit()
            try assertPointer(.arrow)
            scroll.setZoom(scroll.pixelScale, at: CGPoint(x: 600, y: 450))
            try assertPointer(.arrow)
            scroll.setZoom(2, at: CGPoint(x: 600, y: 450))
            try assertPointer(.openHand)
            let origin = scroll.contentView.bounds.origin
            let down = try event(.leftMouseDown)
            canvas.mouseDown(with: down)
            try assertPointer(.closedHand)
            let drag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged,
                location: CGPoint(x: down.locationInWindow.x + 24, y: down.locationInWindow.y + 18),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
            canvas.mouseDragged(with: drag)
            XCTAssertLessThan(scroll.contentView.bounds.minX, origin.x)
            XCTAssertLessThan(scroll.contentView.bounds.minY, origin.y)
            XCTAssertEqual(scroll.pixelScale, 2, accuracy: 0.001)
            let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged,
                location: CGPoint(x: down.locationInWindow.x + 2000, y: down.locationInWindow.y + 2000),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 3, clickCount: 1, pressure: 1))
            NSCursor.arrow.set()
            canvas.mouseDragged(with: outside)
            XCTAssertEqual(NSCursor.current, .closedHand, "An active pan owns the cursor outside the canvas")
            canvas.mouseUp(with: outside)
            try assertPointer(.openHand)
            scroll.fit()
            try assertPointer(.arrow)
            for size in [CGSize(width: 1200, height: 50), CGSize(width: 50, height: 1200)] {
                canvas.setFrameSize(size)
                scroll.setZoom(2, at: CGPoint(x: size.width / 2, y: size.height / 2))
                try assertPointer(.openHand)
                scroll.fit()
                try assertPointer(.arrow)
            }
            canvas.updateTrackingAreas()
            let tracking = try XCTUnwrap(canvas.trackingAreas.first { $0.options.contains(.cursorUpdate) })
            XCTAssertTrue(tracking.options.contains(.inVisibleRect), "Cursor never covers letterbox or native scrollers")
            window.contentView = nil
        }
    }

    func testMouseWheelZoomsAtThePointerWithoutTakingAwayPreciseScrolling() throws {
        let viewport = CGRect(x: 0, y: 0, width: 480, height: 360)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = PreviewScrollView(frame: viewport)
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 4097, height: 2800))
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        let pointer = CGPoint(x: 147, y: 132)
        func wheel(_ units: CGScrollEventUnit, x: Int32 = 0, y: Int32 = 0,
                   flags: CGEventFlags = []) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units,
                                          wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
            cg.flags = flags
            cg.location = CGPoint(x: pointer.x, y: CGFloat(CGDisplayPixelsHigh(CGMainDisplayID())) - pointer.y)
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            XCTAssertEqual(event.hasPreciseScrollingDeltas, units == .pixel)
            return event
        }
        scroll.setZoom(1, at: CGPoint(x: 2048, y: 1400))
        let inward = try wheel(.line, y: 1)
        let anchor = scroll.contentView.convert(inward.locationInWindow, from: nil)
        XCTAssertTrue(scroll.contentView.bounds.contains(anchor))
        scroll.scrollWheel(with: inward)
        XCTAssertGreaterThan(scroll.pixelScale, 1)
        let kept = scroll.contentView.convert(inward.locationInWindow, from: nil)
        XCTAssertEqual(kept.x, anchor.x, accuracy: 3)
        XCTAssertEqual(kept.y, anchor.y, accuracy: 3)
        scroll.scrollWheel(with: try wheel(.line, y: -1))
        XCTAssertEqual(scroll.pixelScale, 1, accuracy: 0.001)
        for event in [try wheel(.line, x: 1), try wheel(.line, y: 1, flags: .maskShift),
                      try wheel(.pixel, y: 15), try wheel(.pixel, x: 15)] {
            scroll.scrollWheel(with: event)
            XCTAssertEqual(scroll.pixelScale, 1, accuracy: 0.001, "Pan must not change magnification")
        }
        scroll.scrollWheel(with: try wheel(.pixel, y: 15, flags: .maskCommand))
        XCTAssertGreaterThan(scroll.pixelScale, 1, "Command + precise scrolling still zooms")
        scroll.setZoom(4, at: anchor)
        scroll.scrollWheel(with: inward)
        XCTAssertEqual(scroll.pixelScale, 4, accuracy: 0.001)
        scroll.setZoom(0.1, at: anchor)
        scroll.scrollWheel(with: try wheel(.line, y: -1))
        XCTAssertEqual(scroll.pixelScale, 0.1, accuracy: 0.001)
    }

    func testNativeZoomKeepsItsAnchorAndUsesBackingPixels() {
        let viewport = CGRect(x: 0, y: 0, width: 480, height: 360)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = PreviewScrollView(frame: viewport)
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 4097, height: 2800))
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        scroll.fit()
        XCTAssertLessThan(scroll.pixelScale, 1)

        scroll.actualSize()
        XCTAssertEqual(scroll.pixelScale, 1, accuracy: 0.001)
        XCTAssertEqual(scroll.magnification, 1 / window.backingScaleFactor, accuracy: 0.001)
        let point = CGPoint(x: 147, y: 132)
        for pixelScale in [1.3, 3.1, 4.0, 2.6, 1.0] {
            let anchor = scroll.contentView.convert(point, from: scroll)
            scroll.setZoom(pixelScale, at: anchor)
            let positioned = scroll.contentView.convert(point, from: scroll)
            XCTAssertEqual(positioned.x, anchor.x, accuracy: 3)
            XCTAssertEqual(positioned.y, anchor.y, accuracy: 3)
            XCTAssertEqual(scroll.pixelScale, pixelScale, accuracy: 0.001)
        }
        scroll.setZoom(100, at: CGPoint(x: 2049, y: 1400))
        XCTAssertEqual(scroll.pixelScale, 4, accuracy: 0.001)
        scroll.setZoom(0.001, at: CGPoint(x: 2049, y: 1400))
        XCTAssertEqual(scroll.pixelScale, 0.1, accuracy: 0.001)
        withExtendedLifetime(window) {}
    }
}

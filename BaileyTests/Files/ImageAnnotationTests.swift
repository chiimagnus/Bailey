import AppKit
import CoreImage
import CoreText
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Bailey

// A real Core Image processor fails at execution, after an image graph has
// been created successfully. It does not reset the user's GPU or mock CIContext.
private nonisolated final class FailingAnnotationRenderKernel: CIImageProcessorKernel {
    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        throw NSError(domain: "Bailey.AnnotationRenderTest", code: 42)
    }
}

@MainActor
final class ImageAnnotationTests: XCTestCase {
    func testNativeAnnotationToolbarFitsNormalAndNarrowPaneWidthsWithoutAWindow() {
        let document = ImageAnnotationDocument(size: CGSize(width: 200, height: 120))
        document.begin()
        add(.spotlight, to: document, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 140, y: 90))
        XCTAssertTrue(document.canEditSpotlightOpacity)

        for scheme in [ColorScheme.light, .dark] {
            func height(_ width: CGFloat) -> CGFloat {
                let host = NSHostingView(rootView: ImageAnnotationToolbar(
                    document: document, focusCanvas: {}, export: {}
                )
                .environment(\.colorScheme, scheme)
                .padding(.horizontal, 8)
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true))
                XCTAssertNil(host.window)
                let size = host.fittingSize
                XCTAssertEqual(size.width, width, accuracy: 1)
                return size.height
            }
            let wide = height(720), normal = height(466), narrow = height(250), tiny = height(110)
            print("ANNOTATION_TOOLBAR scheme=\(scheme) 720/466/250/110 heights=\(wide)/\(normal)/\(narrow)/\(tiny)")
            XCTAssertGreaterThan(wide, 10)
            XCTAssertEqual(normal, wide, accuracy: 2, "A typical pane keeps its toolbar in one row")
            XCTAssertGreaterThan(narrow, wide, "A narrow pane may wrap controls to a second row")
            XCTAssertLessThanOrEqual(tiny, narrow + 12, "Tiny panes scroll the rows instead of taking the canvas")
        }
    }

    func testNativeCanvasKeepsUnchangedFilteredPixelsDuringAnAppendAndPendingComposition() async throws {
        let size = CGSize(width: 240, height: 180)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGImageAlphaInfo.premultipliedLast.rawValue
        let source = try XCTUnwrap(CGContext(data: nil, width: 240, height: 180, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space, bitmapInfo: format))
        for x in stride(from: 0, to: 240, by: 8) {
            source.setFillColor(red: 0.86, green: x.isMultiple(of: 16) ? 0.1 : 0.4, blue: 0.05, alpha: 1)
            source.fill(CGRect(x: x, y: 0, width: 8, height: 180))
        }
        let poster = try XCTUnwrap(source.makeImage())
        let document = ImageAnnotationDocument(size: size)
        document.begin()
        add(.pixelate, to: document, from: CGPoint(x: 16, y: 60), to: CGPoint(x: 80, y: 120))
        add(.blackout, to: document, from: CGPoint(x: 130, y: 60), to: CGPoint(x: 190, y: 120))
        var holdNext = false
        var failNext = false
        var renderFailed = false
        var held: CheckedContinuation<Void, Never>?
        var completedFrames = 0
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 320, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = RasterScrollView(frame: try XCTUnwrap(window.contentView).bounds,
            renderAnnotations: { state, poster, detail, region, scale, original in
                let hold = holdNext, fail = failNext
                holdNext = false
                failNext = false
                let frame = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: detail, region: region, scale: scale, original: original)
                if hold { await withCheckedContinuation { held = $0 } }
                if fail { throw CocoaError(.fileReadCorruptFile) }
                completedFrames += 1
                return frame
            })
        defer { scroll.retire(); held?.resume(); window.close() }
        window.contentView = scroll
        func mount(_ image: CGImage, revision: String, annotations: ImageAnnotationDocument?) {
            scroll.update(RasterPreview(poster: image, pixelSize: size), loadOriginal: nil,
                          animationFrame: nil, paused: nil, toggleAnimation: nil, resourceRevision: revision,
                          viewportPosition: nil, onViewportPositionChange: nil,
                          annotationFile: nil, annotationDocument: annotations, annotationState: annotations?.canvasState,
                          annotationSelection: [], cropDraft: nil, annotationEditing: annotations != nil,
                          canAnnotate: annotations != nil, onFocused: {},
                          onAnnotationFailure: { renderFailed = $0 }, onDetailFailure: { XCTAssertFalse($0) })
            scroll.layoutSubtreeIfNeeded()
        }
        mount(poster, revision: "one", annotations: document)
        let canvas = try XCTUnwrap(scroll.documentView)
        func framePixels() throws -> CGImage {
            let output = try XCTUnwrap(CGContext(data: nil, width: 240, height: 180, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: space, bitmapInfo: format))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: output, flipped: false)
            canvas.draw(canvas.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return try XCTUnwrap(output.makeImage())
        }
        try await waitFor("The original filtered patch has actually published") {
            guard let frame = try? framePixels(), let color = try? pixel(frame, x: 42, y: 90) else { return false }
            return completedFrames > 0 && color.redComponent > 0.65
        }
        let baseline = try pixel(framePixels(), x: 42, y: 90)
        func assertOldPixels(_ stage: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let frame = try framePixels()
            let before = try pixel(frame, x: 42, y: 90)
            XCTAssertEqual(before.redComponent, baseline.redComponent, accuracy: 1 / 255, stage, file: file, line: line)
            XCTAssertEqual(before.greenComponent, baseline.greenComponent, accuracy: 1 / 255, stage, file: file, line: line)
            XCTAssertEqual(before.blueComponent, baseline.blueComponent, accuracy: 1 / 255, stage, file: file, line: line)
            let mask = try pixel(frame, x: 172, y: 90)
            XCTAssertEqual(mask.redComponent, 0, accuracy: 1 / 255, stage, file: file, line: line)
            XCTAssertEqual(mask.alphaComponent, 1, accuracy: 1 / 255, stage, file: file, line: line)
        }
        try assertOldPixels("The published frame is fully opaque in the blackout")
        func send(_ type: NSEvent.EventType, to point: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        func exercise(_ tool: ImageAnnotationTool, start: CGPoint, end: CGPoint) async throws {
            document.tool = tool
            if tool == .filledRectangle { document.color = .custom(red: 0, green: 90, blue: 231, alpha: 255) }
            if tool == .blur {
                XCTAssertNil(document.selectableLayer(at: start, tolerance: 6 / scroll.magnification),
                             "This gesture must add a layer, not grab an older mask")
            }
            let layerCount = document.state.layers.count
            holdNext = true
            try send(.leftMouseDown, to: start)
            try send(.leftMouseDragged, to: end)
            try assertOldPixels("\(tool) drag must keep the old rendered filter and cover the old blackout")
            try send(.leftMouseUp, to: end)
            XCTAssertEqual(document.state.layers.count, layerCount + 1)
            XCTAssertEqual(document.state.layers.last?.kind.rawValue, tool.rawValue)
            try await waitFor("The next real composition is intentionally held") { held != nil }
            try assertOldPixels("\(tool) commit must show the old pixels until the replacement publishes")
            if tool == .blur {
                let nextMask = try pixel(framePixels(), x: 94, y: 90)
                XCTAssertLessThan(nextMask.redComponent, 0.55,
                                  "The new filter hides its region even before the new frame arrives")
                XCTAssertEqual(nextMask.redComponent, nextMask.greenComponent, accuracy: 1 / 255)
                XCTAssertEqual(nextMask.redComponent, nextMask.blueComponent, accuracy: 1 / 255)
                XCTAssertEqual(nextMask.alphaComponent, 1, accuracy: 1 / 255)
            }
            let pending = held
            let previousCount = completedFrames
            held = nil
            pending?.resume()
            try await waitFor("The held composition has reached the publisher") { completedFrames > previousCount }
        }
        try await exercise(.filledRectangle, start: CGPoint(x: 155, y: 74), end: CGPoint(x: 223, y: 106))
        // Start off the older filter: the redaction tool moves an existing mask when it is grabbed.
        try await exercise(.blur, start: CGPoint(x: 100, y: 152), end: CGPoint(x: 64, y: 73))
        XCTAssertEqual(document.state.layers.count, 4)
        let expected = try await ImageAnnotationDrawing.preview(document.canvasState,
            poster: .init(image: poster, rect: document.imageBounds), detail: nil,
            region: document.imageBounds, scale: 1)
        let updated = try pixel(expected.image, x: 72, y: 90)
        try await waitFor("The overlap eventually matches the full cumulative filter composition") {
            guard let frame = try? framePixels(), let current = try? pixel(frame, x: 72, y: 90) else { return false }
            return abs(current.redComponent - updated.redComponent) < 0.012
                && abs(current.greenComponent - updated.greenComponent) < 0.012
        }

        try send(.leftMouseDown, to: CGPoint(x: 87, y: 18))
        try send(.leftMouseDragged, to: CGPoint(x: 120, y: 44))
        failNext = true
        try send(.leftMouseUp, to: CGPoint(x: 120, y: 44))
        XCTAssertEqual(document.state.layers.count, 5)
        try await waitFor("A failed filter results in an error, not a published image") { renderFailed }
        try assertOldPixels("A failed append retains the unchanged filters and blackout")
        let failedFilter = try pixel(framePixels(), x: 104, y: 29)
        XCTAssertLessThan(failedFilter.redComponent, 0.55)
        XCTAssertEqual(failedFilter.redComponent, failedFilter.greenComponent, accuracy: 1 / 255)
        XCTAssertEqual(failedFilter.alphaComponent, 1, accuracy: 1 / 255)

        document.tool = .select
        document.select(at: CGPoint(x: 140, y: 90), tolerance: 0, extending: false)
        XCTAssertEqual(document.selectedLayer?.kind, .blackout)
        document.moveSelection(by: CGPoint(x: 0, y: 40))
        holdNext = true
        mount(poster, revision: "one", annotations: document)
        try await waitFor("A moved mask is awaiting a different composition") { held != nil }
        let moving = try framePixels()
        let unrelatedFilter = try pixel(moving, x: 42, y: 90)
        print("ANNOTATION_PRESENTATION older unrelated filter during mask move: " +
              "\(unrelatedFilter.redComponent),\(unrelatedFilter.greenComponent),\(unrelatedFilter.blueComponent)")
        let latestMask = try pixel(moving, x: 142, y: 135)
        XCTAssertEqual(latestMask.redComponent, 0, accuracy: 1 / 255)
        XCTAssertEqual(latestMask.alphaComponent, 1, accuracy: 1 / 255)
        XCTAssertGreaterThan(try pixel(moving, x: 142, y: 90).redComponent, 0.65,
                             "A moved mask must not leave stale coverage in the old location")

        let movingResult = held
        let countWhileMoving = completedFrames
        held = nil
        movingResult?.resume()
        try await waitFor("The changed mask has published") { completedFrames > countWhileMoving }

        document.removeSelection()
        holdNext = true
        mount(poster, revision: "one", annotations: document)
        try await waitFor("Mask removal is awaiting a different composition") { held != nil }
        XCTAssertGreaterThan(try pixel(framePixels(), x: 142, y: 135).redComponent, 0.65,
                             "A removed mask must not remain in the previous frame")

        source.setFillColor(red: 0.02, green: 0.8, blue: 0.1, alpha: 1)
        source.fill(CGRect(origin: .zero, size: size))
        let nextSource = try XCTUnwrap(source.makeImage())
        mount(nextSource, revision: "two", annotations: nil)
        let obsolete = held
        let previousCount = completedFrames
        held = nil
        obsolete?.resume()
        try await waitFor("The obsolete result has reached the publisher") { completedFrames > previousCount }
        XCTAssertFalse(renderFailed, "The current source must not inherit an older frame's failure")
        XCTAssertGreaterThan(try pixel(framePixels(), x: 42, y: 90).greenComponent, 0.7,
                             "A cached annotation frame from the previous source must never be drawn")
    }

    func testDenseNativeAnnotationDragKeepsThePublishedFrameWithoutRebuildingAllVectors() async throws {
        let size = CGSize(width: 640, height: 360)
        let bounds = CGRect(origin: .zero, size: size)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func bitmap() throws -> CGContext {
            try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        }
        let original = try bitmap()
        original.setFillColor(red: 0.85, green: 0.22, blue: 0.1, alpha: 1)
        original.fill(bounds)
        let poster = try XCTUnwrap(original.makeImage())
        let count = ImageAnnotationState.maximumLayers - 2
        var state = ImageAnnotationState(layers: (0..<count).map { index in
            let x = CGFloat(210 + index % 41 * 9), y = CGFloat(34 + index % 29 * 9)
            return .init(kind: .rectangle, start: CGPoint(x: x, y: y), end: CGPoint(x: x + 8, y: y + 8),
                         color: .black, strokeWidth: 2)
        })
        state.layers.append(.init(kind: .pixelate, start: CGPoint(x: 24, y: 64), end: CGPoint(x: 113, y: 210),
                                  color: .black, strokeWidth: 4))
        let document = ImageAnnotationDocument(size: size, state: state)
        document.begin()
        document.tool = .filledRectangle
        var start: CheckedContinuation<Void, Never>?
        var renderPublished = false
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 720, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = RasterScrollView(frame: try XCTUnwrap(window.contentView).bounds,
            renderAnnotations: { state, poster, detail, region, scale, original in
                await withCheckedContinuation { start = $0 }
                let frame = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: detail, region: region, scale: scale, original: original)
                renderPublished = true
                return frame
            })
        defer { view.retire(); start?.resume(); window.close() }
        window.contentView = view
        view.update(RasterPreview(poster: poster, pixelSize: size), loadOriginal: nil,
                    animationFrame: nil, paused: nil, toggleAnimation: nil, resourceRevision: "dense",
                    viewportPosition: nil, onViewportPositionChange: nil, annotationFile: nil,
                    annotationDocument: document, annotationState: document.canvasState, annotationSelection: [],
                    cropDraft: nil, annotationEditing: true, canAnnotate: true, onFocused: {},
                    onAnnotationFailure: { XCTAssertFalse($0) }, onDetailFailure: { XCTAssertFalse($0) })
        view.layoutSubtreeIfNeeded()
        try await waitFor("Dense preview is intentionally held before publication") { start != nil }
        let canvas = try XCTUnwrap(view.documentView)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, CGPoint(x: 125, y: 90)),
                              (.leftMouseDragged, CGPoint(x: 195, y: 165))] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { canvas.mouseDown(with: event) }
            else { canvas.mouseDragged(with: event) }
        }
        let graphics = try bitmap()
        func drawTimes() -> (median: Double, p95: Double) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: graphics, flipped: false)
            canvas.draw(bounds)
            let durations = (0..<31).map { _ -> Double in
                let startTime = ContinuousClock.now
                canvas.draw(bounds)
                let time = startTime.duration(to: .now).components
                return Double(time.seconds) * 1_000 + Double(time.attoseconds) / 1e15
            }.sorted()
            return (durations[15], durations[29])
        }
        let fallback = drawTimes()
        let initial = start
        start = nil
        initial?.resume()
        try await waitFor("The dense frame has reached the publisher") { renderPublished }
        let retained = drawTimes()
        let frame = try XCTUnwrap(graphics.makeImage())
        XCTAssertEqual(document.state.layers.count, ImageAnnotationState.maximumLayers - 1)
        XCTAssertGreaterThan(try pixel(frame, x: 62, y: 108).redComponent, 0.8)
        XCTAssertLessThan(try pixel(frame, x: 62, y: 108).greenComponent, 0.3)
        print("ANNOTATION_PRESENTATION 640x360 1023+1 layers, 31 draws, fallback median/p95=" +
              "\(fallback.median)/\(fallback.p95)ms retained median/p95=\(retained.median)/\(retained.p95)ms")
    }

    func testSwitchingImageTabsCannotPublishTheFormerCopyAfterTheNewOne() async throws {
        let folder = try makeRoot()
        let firstURL = folder.appending(path: "First.png")
        let secondURL = folder.appending(path: "Second.png")
        let firstBytes = try png(width: 90, height: 60)
        let secondBytes = try png(width: 140, height: 110)
        try firstBytes.write(to: firstURL)
        try secondBytes.write(to: secondURL)
        let first = try await open(firstURL)
        let second = try await open(secondURL)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally(); first.retireContent(); second.retireContent() }

        var firstCopy: CheckedContinuation<Void, Never>?
        var formerCopyReturned = false
        var formerCopyWasCancelled = false
        let output = ImageAnnotationOutput(copyImage: { file, revision, destination in
            let former = file === first
            defer { if former { formerCopyReturned = true } }
            if former {
                await withCheckedContinuation { firstCopy = $0 }
                formerCopyWasCancelled = Task.isCancelled
            }
            try await file.copyAnnotatedImage(request: revision, to: destination)
        })
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 360, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = RasterScrollView(frame: try XCTUnwrap(window.contentView).bounds, annotationOutput: output)
        defer { scroll.retire(); firstCopy?.resume(); window.close() }
        window.contentView = scroll
        func mount(_ file: FileTab) throws {
            guard case .image(let image) = file.content else {
                return XCTFail("The synthetic tab must be an image")
            }
            let document = try XCTUnwrap(file.imageAnnotations)
            scroll.update(image, loadOriginal: nil, animationFrame: nil, paused: nil, toggleAnimation: nil,
                          resourceRevision: file.fileContentRevision, viewportPosition: nil,
                          onViewportPositionChange: nil, annotationFile: file, annotationDocument: document,
                          annotationState: document.canvasState, annotationSelection: [], cropDraft: nil,
                          annotationEditing: false, canAnnotate: true, onFocused: {},
                          onAnnotationFailure: { XCTAssertFalse($0) }, onDetailFailure: { XCTAssertFalse($0) })
        }
        try mount(first)
        output.copy(first, to: pasteboard)
        try await waitFor("The former tab's real copy is held before its original read") { firstCopy != nil }
        try mount(second)
        output.copy(second, to: pasteboard)
        try await waitFor("The newly mounted tab publishes to the same pasteboard") {
            pasteboard.data(forType: .png) != nil && !output.isBusy
        }
        let currentBytes = try XCTUnwrap(pasteboard.data(forType: .png))
        let currentImage = try image(currentBytes)
        XCTAssertEqual(currentImage.width, 140)
        XCTAssertEqual(currentImage.height, 110)

        let old = firstCopy
        firstCopy = nil
        old?.resume()
        try await waitFor("The formerly suspended copy has returned") { formerCopyReturned }
        await Task.yield()
        XCTAssertTrue(formerCopyWasCancelled)
        XCTAssertEqual(pasteboard.data(forType: .png), currentBytes)
        XCTAssertNil(output.notice)
        XCTAssertEqual(try Data(contentsOf: firstURL), firstBytes)
        XCTAssertEqual(try Data(contentsOf: secondURL), secondBytes)
    }

    private func makeRoot(on volume: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let root = volume.appendingPathComponent("bailey-annotations-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func png(width: Int = 160, height: Int = 120, offset: Int = 0) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width / 2, by: 4) {
                let gray: CGFloat = ((x / 4 + y / 4 + offset) % 2 == 0) ? 1 : 0
                context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 4, height: 4))
            }
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func waitFor(_ label: String, timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(label)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func open(_ path: URL, backend: LocalWorkspaceBackend = .shared) async throws -> FileTab {
        let file = FileTab(path: path.path, backend: backend, workspaceIdentity: nil)
        file.loadIfNeeded()
        try await waitFor("Open original image and its annotation document") {
            if case .image = file.content { return true }
            return false
        }
        return file
    }

    private func add(_ tool: ImageAnnotationTool, to document: ImageAnnotationDocument,
                     from first: CGPoint, to last: CGPoint) {
        if !document.isEditing { document.begin() }
        document.tool = tool
        if tool == .crop {
            stageCrop(document, from: first, to: last)
            document.applyCrop()
        } else {
            document.commitGesture(from: first, to: last)
        }
    }

    private func stageCrop(_ document: ImageAnnotationDocument, from start: CGPoint, to end: CGPoint) {
        let bounds = document.imageBounds
        guard let draft = document.cropDraft,
              let rect = ImageCropDrag(start: start, rect: draft, bounds: bounds, tolerance: 0)
                .proposed(at: end, in: bounds, ratio: document.cropRatio.value(in: document.size), snap: 0) else {
            XCTFail("Expected a crop from this drag")
            return
        }
        document.updateCrop(rect)
    }

    private func image(_ bytes: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> NSColor {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let alpha = CGFloat(bytes[3]) / 255
        let scale = alpha > 0 ? 255 * alpha : 1
        return NSColor(srgbRed: CGFloat(bytes[0]) / scale, green: CGFloat(bytes[1]) / scale,
                       blue: CGFloat(bytes[2]) / scale, alpha: alpha)
    }

    func testFreehandHighlighterKeepsInkSeparateFromTheOCRRectangle() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 160, height: 120))
        document.begin()
        document.tool = try XCTUnwrap(ImageAnnotationTool(rawValue: "freehandHighlighter"))
        let start = CGPoint(x: 16, y: 20), corner = CGPoint(x: 60, y: 70), end = CGPoint(x: 113, y: 20)
        document.commitGesture(from: start, to: start)
        XCTAssertTrue(document.state.layers.isEmpty, "A click alone does not mark the canvas")
        document.color = .black
        document.setStrokeWidth(7)
        XCTAssertTrue(document.canEditColor)
        XCTAssertTrue(document.canEditStrokeWidth)
        document.commitGesture(from: start, to: end, via: [corner])
        let stroke = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(stroke.kind.rawValue, "freehandHighlighter")
        XCTAssertEqual(stroke.via, [corner])
        XCTAssertTrue(stroke.hit(corner, tolerance: 0))
        XCTAssertFalse(stroke.hit(CGPoint(x: 63, y: 24), tolerance: 0))
        document.undoManager.undo()
        XCTAssertTrue(document.state.layers.isEmpty)
        document.undoManager.redo()
        XCTAssertEqual(document.state.layers, [stroke])

        document.tool = .pen
        XCTAssertEqual(document.color, .black, "Freehand tools share the regular color and width")
        XCTAssertEqual(document.strokeWidth, 7)
        document.tool = .highlight
        XCTAssertEqual(document.color, .yellow, "The OCR rectangle keeps its separate color")
        XCTAssertFalse(document.canEditStrokeWidth)
        document.commitGesture(from: start, to: corner)
        XCTAssertEqual(document.state.layers.map(\.kind.rawValue), ["freehandHighlighter", "highlight"])
        let copy = try JSONDecoder().decode(ImageAnnotationState.self,
                                           from: JSONEncoder().encode(document.state)).validated(in: document.size)
        XCTAssertEqual(copy, document.state)
    }

    func testFreehandHighlighterKeepsItsMeasuredShapeAndMultiplyThroughExport() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let context = try XCTUnwrap(CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 92, y: 0, width: 10, height: 120))
        let source = try XCTUnwrap(context.makeImage())
        let poster = RasterDetail.Patch(image: source, rect: bounds)
        func stroke(_ start: CGPoint, _ end: CGPoint, width: CGFloat, color: ImageAnnotationColor = .black,
                    via: [CGPoint] = []) -> ImageAnnotationLayer {
            .init(kind: .freehandHighlighter, start: start, end: end, color: color, strokeWidth: width, via: via)
        }
        for (nominal, expected) in [(1, 2), (3, 6), (7, 14), (10, 20), (15, 30), (25, 50)] {
            let layer = stroke(CGPoint(x: 20, y: 60), CGPoint(x: 140, y: 60), width: CGFloat(nominal))
            let rendered = try await ImageAnnotationDrawing.preview(.init(layers: [layer]), poster: poster,
                                                                    detail: nil, region: bounds, scale: 1).image
            let covered = try (30...90).filter { try pixel(rendered, x: 65, y: $0).redComponent < 0.99 }
            XCTAssertEqual(covered.count, expected, "The original-pixel width matches the native sample")
            XCTAssertEqual(try pixel(rendered, x: 65, y: 60).redComponent, 178.0 / 255, accuracy: 0.008)
            if nominal == 25 {
                XCTAssertEqual(try pixel(rendered, x: 9, y: 60).redComponent, 178.0 / 255, accuracy: 0.008)
                XCTAssertEqual(try pixel(rendered, x: 5, y: 60).redComponent, 1, accuracy: 0.003)
                XCTAssertEqual(try pixel(rendered, x: 9, y: 83).redComponent, 1, accuracy: 0.003)
                XCTAssertTrue(layer.hit(CGPoint(x: 9, y: 60), tolerance: 0))
                XCTAssertFalse(layer.hit(CGPoint(x: 9, y: 83), tolerance: 0))
            }
        }

        let start = CGPoint(x: 20, y: 75), end = CGPoint(x: 140, y: 75)
        let crop = CGRect(x: 16, y: 8, width: 128, height: 104)
        let state = ImageAnnotationState(layers: [
            stroke(start, end, width: 7, via: [CGPoint(x: 62, y: 75), CGPoint(x: 111, y: 75)]),
            stroke(CGPoint(x: 45, y: 45), CGPoint(x: 45, y: 95), width: 7),
            stroke(CGPoint(x: 20, y: 24), CGPoint(x: 140, y: 24), width: 7, color: .yellow),
            stroke(CGPoint(x: 20, y: 101), CGPoint(x: 140, y: 101), width: 3,
                   via: [CGPoint(x: 140, y: 101), CGPoint(x: 20, y: 101)]),
            stroke(CGPoint(x: 20, y: 10), CGPoint(x: 140, y: 10), width: 1,
                   color: .custom(red: 0, green: 0, blue: 0, alpha: 128)),
        ], crop: crop)
        for scale: CGFloat in [0.5, 1, 2] {
            let width = Int(crop.width * scale), height = Int(crop.height * scale)
            let preview = try await ImageAnnotationDrawing.preview(
                state, poster: poster, detail: nil, region: crop, scale: scale).image
            let exported = try image(await ImageAnnotationDrawing.export(
                state, source: .whole(source), options: .init(width: width, height: height)))
            func coordinate(_ x: Int, _ y: Int) -> (Int, Int) {
                (Int((CGFloat(x) - crop.minX) * scale), Int((CGFloat(y) - crop.minY) * scale))
            }
            for (x, y) in [(65, 75), (45, 75), (93, 24), (65, 24), (65, 101), (65, 10)] {
                let (px, py) = coordinate(x, y)
                let shown = try pixel(preview, x: px, y: py)
                let saved = try pixel(exported, x: px, y: py)
                XCTAssertEqual(shown.redComponent, saved.redComponent, accuracy: 0.005)
                XCTAssertEqual(shown.blueComponent, saved.blueComponent, accuracy: 0.005)
            }
            if scale == 1 {
                func sample(_ x: Int, _ y: Int) throws -> NSColor {
                    let (px, py) = coordinate(x, y)
                    return try pixel(exported, x: px, y: py)
                }
                XCTAssertEqual(try sample(65, 75).redComponent, 178.0 / 255, accuracy: 0.008)
                XCTAssertEqual(try sample(45, 75).redComponent, 124.0 / 255, accuracy: 0.008,
                               "Two different strokes accumulate")
                XCTAssertEqual(try sample(65, 101).redComponent, 178.0 / 255, accuracy: 0.008,
                               "A single retraced stroke paints only once")
                XCTAssertEqual(try sample(93, 24).redComponent, 0, accuracy: 0.003)
                XCTAssertEqual(try sample(65, 24).blueComponent, 178.0 / 255, accuracy: 0.008)
                XCTAssertEqual(try sample(65, 10).redComponent, 217.0 / 255, accuracy: 0.008)
            }
        }
    }

    func testUnlockedFreehandEditsAnyLayerUsingTheSelectionStyleAndUndo() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 160, height: 120))
        let start = CGPoint(x: 16, y: 20), end = CGPoint(x: 116, y: 45)
        add(.filledRectangle, to: document, from: start, to: end)
        let prior = try XCTUnwrap(document.state.layers.first)
        document.tool = .freehandHighlighter
        XCTAssertTrue(document.isFreehandCanvasLocked)
        XCTAssertFalse(document.selectsLayers)
        let touch = CGPoint(x: 66, y: 32)
        document.toggleFreehandCanvasLock()
        XCTAssertTrue(document.selectsLayers)
        document.select(at: touch, tolerance: 0, extending: false)
        XCTAssertTrue(document.canEditColor)
        XCTAssertFalse(document.canEditStrokeWidth, "Selected fill has no stroke although a pen is still active")
        document.commitGesture(from: touch, to: CGPoint(x: 66, y: 84))
        XCTAssertEqual(document.state.layers.first?.id, prior.id)
        XCTAssertEqual(document.state.layers.first?.start, CGPoint(x: 16, y: 72))
        document.color = .green
        XCTAssertEqual(document.state.layers.first?.color, .green)
        document.undoManager.undo()
        XCTAssertEqual(document.state.layers.first?.color, prior.color)
        document.tool = .pen
        XCTAssertTrue(document.selectsLayers, "Pen and highlighter share the unlocked canvas")
        document.select(at: CGPoint(x: 66, y: 84), tolerance: 0, extending: false)
        XCTAssertEqual(document.canvasSelection, [prior.id])
        document.toggleFreehandCanvasLock()
        XCTAssertFalse(document.selectsLayers)
        XCTAssertTrue(document.canvasSelection.isEmpty)
        XCTAssertTrue(document.canEditStrokeWidth)
        document.undoManager.undo()
        XCTAssertEqual(document.state.layers, [prior])
    }

    func testFreehandHighlighterReportsRegionalCostAtTheSharedPointBudget() async throws {
        let region = CGRect(x: 0, y: 0, width: 640, height: 360)
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(region)
        let poster = RasterDetail.Patch(image: try XCTUnwrap(context.makeImage()), rect: region)
        let clock = ContinuousClock()
        for (count, samples) in [(8, 256), (32, 256), (32, ImageAnnotationLayer.maximumStrokePoints)] {
            let state = ImageAnnotationState(layers: (0..<count).map { row in
                let points = (0..<samples).map { i in
                    let t = CGFloat(i) / CGFloat(samples - 1)
                    return CGPoint(x: 20 + 600 * t,
                                   y: 20 + CGFloat(row) * 9 + 13 * sin(t * .pi * 3))
                }
                return .init(kind: .freehandHighlighter, start: points[0], end: points[samples - 1],
                             color: .blue, strokeWidth: 7, via: Array(points.dropFirst().dropLast()))
            })
            XCTAssertEqual(state.strokePointCount, count * samples)
            let valid = try state.validated(in: region.size)
            var milliseconds: [Double] = []
            for _ in 0..<7 {
                let start = clock.now
                let patch = try await ImageAnnotationDrawing.preview(valid, poster: poster, detail: nil,
                                                                      region: region, scale: 1)
                let duration = (clock.now - start).components
                milliseconds.append(Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15)
                XCTAssertEqual(patch.image.width, 640)
            }
            milliseconds.sort()
            print("Freehand regional render strokes=\(count) points=\(count * samples) "
                  + "median_ms=\(milliseconds[3]) max_ms=\(milliseconds[6])")
        }
    }

    func testRedactionSelectsNewMasksAndDoesNotBorrowTheDrawingWidth() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 300, height: 200))
        document.begin()
        document.tool = .pen
        document.setStrokeWidth(25)
        document.tool = .pixelate
        document.commitGesture(from: CGPoint(x: 50, y: 40), to: CGPoint(x: 160, y: 130))
        let mask = try XCTUnwrap(document.state.layers.last)
        XCTAssertEqual(mask.kind, .pixelate)
        XCTAssertEqual(mask.strokeWidth * 4, 10, "Pixelate begins with its own ten-pixel block size")
        XCTAssertEqual(document.selectedLayer?.id, mask.id, "The new mask is immediately editable")
        XCTAssertFalse(document.canEditStrokeWidth, "Redaction strength is separate from the six drawing widths")
        document.tool = .pen
        XCTAssertEqual(document.strokeWidth, 25)
    }

    func testRedactionEditsOnlySelectedMasksAndCommitsOneUndoPerStrengthDrag() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 310, height: 200))
        document.begin()
        document.tool = .blackout
        let a = CGPoint(x: 20, y: 40), b = CGPoint(x: 95, y: 90)
        let c = CGPoint(x: 155, y: 40), d = CGPoint(x: 230, y: 90)
        document.commitGesture(from: a, to: b)
        document.select(at: c, tolerance: 0, extending: false)
        document.commitGesture(from: c, to: d)
        let original = document.state
        XCTAssertEqual(original.layers.map(\.kind), [.blackout, .blackout])

        document.tool = .select
        document.select(at: CGPoint(x: 60, y: 65), tolerance: 0, extending: false)
        XCTAssertTrue(document.canEditRedactionStyle)
        XCTAssertFalse(document.canEditRedactionStrength)
        document.setRedactionStyle(.pixelate)
        XCTAssertEqual(document.state.layers.map(\.kind), [.pixelate, .blackout])
        XCTAssertEqual(document.state.layers[1], original.layers[1], "Unselected opaque mask must not be weakened")
        XCTAssertEqual(document.selectedLayer?.id, original.layers[0].id)
        XCTAssertEqual(document.selectedLayer?.bounds, original.layers[0].bounds)
        XCTAssertEqual(document.redactionStrength, 10)
        document.undoManager.undo()
        XCTAssertEqual(document.state, original)
        document.undoManager.redo()
        let previous = document.state

        document.editRedactionStrength(true)
        document.setRedactionStrength(17.5)
        XCTAssertEqual(document.canvasState.layers[0].redactionStrength, 17.5)
        XCTAssertEqual(document.state, previous, "A slider drag only previews until release")
        document.setRedactionStrength(100)
        XCTAssertEqual(document.canvasState.layers[0].redactionStrength, 30)
        document.editRedactionStrength(false)
        XCTAssertEqual(document.selectedLayer?.redactionStrength, 30)
        XCTAssertEqual(document.state.layers[1], original.layers[1])
        document.undoManager.undo()
        XCTAssertEqual(document.state, previous)
        document.undoManager.redo()
        XCTAssertEqual(document.selectedLayer?.redactionStrength, 30)

        document.activateRedactionTool()
        XCTAssertEqual(document.tool, .pixelate)
        XCTAssertTrue(document.canvasSelection.isEmpty)
        let beforeDefault = document.state
        document.setRedactionStyle(.blur)
        document.setRedactionStrength(12.25)
        XCTAssertEqual(document.state, beforeDefault, "A new default never reprocesses either existing mask")
        let e = CGPoint(x: 35, y: 130), f = CGPoint(x: 100, y: 164)
        document.commitGesture(from: e, to: f)
        let newMask = try XCTUnwrap(document.selectedLayer)
        XCTAssertEqual(newMask.kind, .blur)
        XCTAssertEqual(newMask.redactionStrength, 12.25)
        XCTAssertEqual(document.state.layers.prefix(2), beforeDefault.layers.prefix(2))
        let reopened = try JSONDecoder().decode(ImageAnnotationState.self,
                                               from: JSONEncoder().encode(document.state)).validated(in: document.size)
        XCTAssertEqual(reopened, document.state)
    }

    func testLegacyRedactionOutsideTheSliderRangeIsNotChangedBySelectionOrFocus() throws {
        let bounds = CGSize(width: 300, height: 200)
        let layer = ImageAnnotationLayer(kind: .pixelate, start: CGPoint(x: 20, y: 20),
                                         end: CGPoint(x: 260, y: 160), color: .red, strokeWidth: 25)
        let initial = ImageAnnotationState(layers: [layer])
        let document = ImageAnnotationDocument(size: bounds, state: initial)
        document.begin()
        document.select(at: CGPoint(x: 100, y: 50), tolerance: 0, extending: false)
        XCTAssertEqual(document.selectedLayer?.redactionStrength, 100)
        document.editRedactionStrength(true)
        XCTAssertEqual(document.canvasState, initial)
        document.editRedactionStrength(false)
        XCTAssertEqual(document.state, initial, "Old mask geometry and filter stay unchanged until an edit")
        XCTAssertFalse(document.undoManager.canUndo)
        document.setRedactionStrength(30)
        XCTAssertEqual(document.selectedLayer?.redactionStrength, 30)
        document.undoManager.undo()
        XCTAssertEqual(document.state, initial)
    }

    func testPixelReadbackPreservesTaggedSRGBAndDisplayP3() throws {
        for space in ImageAnnotationDrawing.ColorSpace.allCases {
            let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                bytesPerRow: 0, space: try XCTUnwrap(space.value),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(srgbRed: 47.0 / 255, green: 138.0 / 255, blue: 191.0 / 255, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            let image = try XCTUnwrap(context.makeImage())
            let actual = try pixel(image, x: 0, y: 0)
            XCTAssertEqual(actual.redComponent, 47.0 / 255, accuracy: 0.006, space.rawValue)
            XCTAssertEqual(actual.greenComponent, 138.0 / 255, accuracy: 0.006, space.rawValue)
            XCTAssertEqual(actual.blueComponent, 191.0 / 255, accuracy: 0.006, space.rawValue)
        }
    }

    func testConfirmedExportReplacesOnlyTheAcceptedIndependentFile() async throws {
        let root = try makeRoot()
        let original = try png()
        let source = root.appendingPathComponent("original.png")
        let output = root.appendingPathComponent("export.png")
        try original.write(to: source)
        let file = try await open(source)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        add(.arrow, to: document, from: CGPoint(x: 30, y: 10), to: CGPoint(x: 120, y: 90))
        let revision = file.fileContentRevision
        let options = ImageAnnotationDrawing.Options(width: 160, height: 120)
        let previous = try png(offset: 1)
        try previous.write(to: output)
        let target = try await file.prepareAnnotationExport(request: revision, options: options, to: output)
        XCTAssertTrue(target.replacesExistingFile)
        XCTAssertEqual(try Data(contentsOf: output), previous, "Confirmation preparation is read-only")
        do {
            try await file.exportAnnotatedImage(request: revision, options: options, to: output)
            XCTFail("An existing output still requires confirmation")
        } catch {}
        try await file.exportAnnotatedImage(request: revision, options: options, to: output, confirmedTarget: target)
        let rendered = try Data(contentsOf: output)
        XCTAssertNotEqual(rendered, previous)
        XCTAssertEqual(try image(rendered).width, 160)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertTrue(file.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ImageAnnotationSidecar.path(for: source.path)))

        let stale = try await file.prepareAnnotationExport(request: revision, options: options, to: output)
        try previous.write(to: output, options: .atomic)
        do {
            try await file.exportAnnotatedImage(request: revision, options: options, to: output, confirmedTarget: stale)
            XCTFail("A replacement after confirmation must not overwrite new bytes")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: output), previous)
        let link = root.appendingPathComponent("alias.png")
        try FileManager.default.linkItem(at: source, to: link)
        for forbidden in [source, link] {
            do {
                _ = try await file.prepareAnnotationExport(request: revision, options: options, to: forbidden)
                XCTFail("The original and hard-link alias must not be replacement targets")
            } catch {}
        }
        let protectedOutputSidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: output.path))
        try Data("protected".utf8).write(to: protectedOutputSidecar)
        do {
            _ = try await file.prepareAnnotationExport(request: revision, options: options, to: output)
            XCTFail("An annotated image must not be a replacement target")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: output), previous)
        XCTAssertEqual(try Data(contentsOf: protectedOutputSidecar), Data("protected".utf8))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testMutationLockAndRetirementRejectStaleAnnotationActions() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("locked.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        let doc = try XCTUnwrap(file.imageAnnotations)
        let start = CGPoint(x: 10, y: 10), end = CGPoint(x: 30, y: 30)
        doc.begin()
        doc.tool = .rectangle
        let locked = await file.beginFileMutation()
        XCTAssertTrue(locked)
        XCTAssertFalse(doc.canMutate)
        doc.commitGesture(from: start, to: end)
        XCTAssertTrue(doc.state.isEmpty)
        XCTAssertFalse(file.isDirty)
        file.endFileMutation()
        doc.commitGesture(from: start, to: end)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(doc.state.layers.count, 1)
        file.retireContent()
        XCTAssertFalse(doc.canMutate)
        doc.commitGesture(from: start, to: end)
        XCTAssertEqual(doc.state.layers.count, 1)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ImageAnnotationSidecar.path(for: path.path)))
    }

    func testCropDragIsNotACommittedEdit() {
        let document = ImageAnnotationDocument(size: CGSize(width: 100, height: 80))
        document.begin()
        document.tool = .crop
        stageCrop(document, from: CGPoint(x: 12, y: 10), to: CGPoint(x: 88, y: 60))
        XCTAssertNil(document.state.crop)
        XCTAssertFalse(document.isDirty)
        XCTAssertFalse(document.undoManager.canUndo)
        XCTAssertEqual(document.cropDraft, CGRect(x: 12, y: 10, width: 76, height: 50))
        document.setCropRatio(.square)
        XCTAssertEqual(document.cropDraft, CGRect(x: 25, y: 10, width: 50, height: 50))
        document.cancelCrop()
        XCTAssertEqual(document.tool, .select)
        XCTAssertNil(document.state.crop)
        XCTAssertFalse(document.undoManager.canUndo)

        document.tool = .crop
        document.setCropRatio(.free)
        stageCrop(document, from: CGPoint(x: 88, y: 60), to: CGPoint(x: 12, y: 10))
        document.applyCrop()
        let committed = CGRect(x: 12, y: 10, width: 76, height: 50)
        XCTAssertEqual(document.state.crop, committed)
        XCTAssertNil(document.cropDraft)
        document.undoManager.undo()
        XCTAssertNil(document.state.crop)
        document.undoManager.redo()
        XCTAssertEqual(document.state.crop, committed)
    }

    func testCropHandlesMoveSnapAndConstrainToOriginalPixels() throws {
        let image = CGRect(x: 0, y: 0, width: 120, height: 90)
        let rect = CGRect(x: 20, y: 15, width: 60, height: 50)
        let corner = ImageCropDrag(start: CGPoint(x: 80, y: 65), rect: rect, bounds: image, tolerance: 3)
        XCTAssertEqual(corner.proposed(at: CGPoint(x: 118, y: 83), in: image, ratio: nil, snap: 3),
                       CGRect(x: 20, y: 15, width: 100, height: 68))
        XCTAssertEqual(corner.proposed(at: CGPoint(x: 118, y: 83), in: image, ratio: nil, snap: 0),
                       CGRect(x: 20, y: 15, width: 98, height: 68))
        XCTAssertEqual(corner.proposed(at: CGPoint(x: 125, y: 95), in: image, ratio: nil, snap: 0),
                       CGRect(x: 20, y: 15, width: 100, height: 75))
        let square = try XCTUnwrap(corner.proposed(at: CGPoint(x: 118, y: 83), in: image, ratio: 1, snap: 3))
        XCTAssertEqual(square.size, CGSize(width: 75, height: 75))
        XCTAssertEqual(square.origin, rect.origin)
        let mover = ImageCropDrag(start: CGPoint(x: 41, y: 40), rect: rect, bounds: image, tolerance: 3)
        XCTAssertEqual(mover.proposed(at: CGPoint(x: -20, y: 200), in: image, ratio: nil, snap: 3),
                       CGRect(x: 0, y: 40, width: 60, height: 50))
    }

    func testColorPaletteKeepsNamedAndCustomSRGBBytes() throws {
        XCTAssertEqual(ImageAnnotationColor.allCases.map(\.rawValue),
                       ["black", "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "white"])
        for raw in ["#2F8ABF", "#2F8ABF80", "#00000000", "#FFFFFF"] {
            let color = try XCTUnwrap(ImageAnnotationColor(rawValue: raw))
            let encoded = try JSONEncoder().encode(color)
            XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "\"\(raw)\"")
            XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationColor.self, from: encoded), color)
        }
        for raw in ["#", "2F8ABF", "#GGGGGG", "#12345", "#1234567", "#123456789", "#+12345", "clear", "red\n"] {
            XCTAssertNil(ImageAnnotationColor(rawValue: raw), raw)
            XCTAssertThrowsError(try JSONDecoder().decode(ImageAnnotationColor.self,
                                                        from: JSONEncoder().encode(raw)), raw)
        }
        XCTAssertEqual(ImageAnnotationColor(rawValue: "#2f8abf80")?.rawValue, "#2F8ABF80")
        XCTAssertEqual(ImageAnnotationColor(cgColor: CGColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 0.5))?.rawValue,
                       "#33669980")
        let hex = ["000000", "F83442", "FF8B00", "FFE000", "3FD651", "2DCEC1", "007AFF", "8951FF", "FE2D6B", "FFFFFF"]
        for (color, expected) in zip(ImageAnnotationColor.allCases, hex) {
            XCTAssertEqual(ImageAnnotationColor(cgColor: color.cgColor)?.rawValue, "#" + expected)
            XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationColor.self, from: JSONEncoder().encode(color)), color)
        }
    }

    func testCustomColorAlphaSurvivesSidecarPreviewAndBothExportSpaces() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let context = try XCTUnwrap(CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let source = try XCTUnwrap(context.makeImage())
        let version = WorkspaceFileVersion(data: try png())
        for alpha in [UInt8(0), 128, 255] {
            let document = ImageAnnotationDocument(size: bounds.size)
            document.begin()
            document.tool = .filledRectangle
            document.color = .custom(red: 47, green: 138, blue: 191, alpha: alpha)
            document.commitGesture(from: CGPoint(x: 20, y: 30), to: CGPoint(x: 140, y: 90))
            let encoded = try await ImageAnnotationSidecar.encode(document.state, version: version, size: bounds.size)
            XCTAssertEqual(try ImageAnnotationSidecar.decode(encoded, version: version, size: bounds.size), document.state)
            let preview = try await ImageAnnotationDrawing.preview(document.state,
                poster: .init(image: source, rect: bounds), detail: nil, region: bounds, scale: 1)
            let expected = CGFloat(alpha) / 255
            let value = try pixel(preview.image, x: 60, y: 60)
            XCTAssertEqual(value.redComponent, 47 / 255 * expected + 1 - expected, accuracy: 0.015)
            XCTAssertEqual(value.greenComponent, 138 / 255 * expected + 1 - expected, accuracy: 0.015)
            XCTAssertEqual(value.blueComponent, 191 / 255 * expected + 1 - expected, accuracy: 0.015)
            for colorSpace in ImageAnnotationDrawing.ColorSpace.allCases {
                var options = ImageAnnotationDrawing.Options(width: 160, height: 120)
                options.colorSpace = colorSpace
                let bytes = try await ImageAnnotationDrawing.export(document.state, source: .whole(source), options: options)
                let exported = try pixel(image(bytes), x: 60, y: 60)
                XCTAssertEqual(exported.redComponent, value.redComponent, accuracy: 0.015, colorSpace.rawValue)
                XCTAssertEqual(exported.greenComponent, value.greenComponent, accuracy: 0.015, colorSpace.rawValue)
                XCTAssertEqual(exported.blueComponent, value.blueComponent, accuracy: 0.015, colorSpace.rawValue)
                XCTAssertEqual(exported.alphaComponent, 1, accuracy: 0.005)
            }
            add(.blackout, to: document, from: CGPoint(x: 30, y: 40), to: CGPoint(x: 100, y: 80))
            let redacted = try await ImageAnnotationDrawing.export(document.state, source: .whole(source),
                options: .init(width: 160, height: 120))
            let black = try pixel(image(redacted), x: 60, y: 60)
            XCTAssertLessThan(black.redComponent, 0.005)
            XCTAssertLessThan(black.greenComponent, 0.005)
            XCTAssertLessThan(black.blueComponent, 0.005)
            XCTAssertEqual(black.alphaComponent, 1, accuracy: 0.005)
        }
    }

    func testColoredToolsCompositeBeforeConvertingEitherSourceOrOutputSpace() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let tools: [ImageAnnotationTool] = [.pen, .arrow, .rectangle, .ellipse, .text, .number, .line,
                                           .filledRectangle, .highlight]
        let samples = [CGPoint(x: 20, y: 30), CGPoint(x: 25, y: 25), CGPoint(x: 40, y: 40),
                       CGPoint(x: 60, y: 60), CGPoint(x: 100, y: 70), CGPoint(x: 139, y: 89)]
        for sourceSpace in ImageAnnotationDrawing.ColorSpace.allCases {
            let context = try XCTUnwrap(CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8,
                bytesPerRow: 0, space: try XCTUnwrap(sourceSpace.value),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(bounds)
            let source = try XCTUnwrap(context.makeImage())
            var testStates = tools.map { tool -> (String, ImageAnnotationState) in
                let document = ImageAnnotationDocument(size: bounds.size)
                document.begin()
                document.tool = tool
                document.color = .custom(red: 47, green: 138, blue: 191, alpha: 128)
                document.commitGesture(from: CGPoint(x: 20, y: 30), to: CGPoint(x: 140, y: 90))
                if tool == .text { document.textEdit?.text = "RGB"; document.commitText() }
                XCTAssertEqual(document.state.layers.count, 1)
                return (tool.rawValue, document.state)
            }
            let legacy: [ImageAnnotationLayer.Kind] = [.openArrow, .doubleArrow, .curvedArrow]
            testStates += legacy.map { kind in
                let layer = ImageAnnotationLayer(kind: kind, start: CGPoint(x: 20, y: 30),
                    end: CGPoint(x: 140, y: 90), color: .custom(red: 47, green: 138, blue: 191, alpha: 128),
                    strokeWidth: 2)
                return ("Legacy " + kind.rawValue, ImageAnnotationState(layers: [layer]))
            }
            for (tool, state) in testStates {
                let preview = try await ImageAnnotationDrawing.preview(state,
                    poster: .init(image: source, rect: bounds), detail: nil, region: bounds, scale: 1)
                for outputSpace in ImageAnnotationDrawing.ColorSpace.allCases {
                    var options = ImageAnnotationDrawing.Options(width: 160, height: 120)
                    options.colorSpace = outputSpace
                    let output = try image(await ImageAnnotationDrawing.export(state,
                        source: .whole(source), options: options))
                    for point in samples {
                        let a = try pixel(preview.image, x: Int(point.x), y: Int(point.y))
                        let b = try pixel(output, x: Int(point.x), y: Int(point.y))
                        let label = "\(tool) \(sourceSpace.rawValue) → \(outputSpace.rawValue) at \(point)"
                        XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 0.012, label)
                        XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: 0.012, label)
                        XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 0.012, label)
                        XCTAssertEqual(a.alphaComponent, b.alphaComponent, accuracy: 0.005, label)
                    }
                }
            }
        }
    }

    func testObservedStrokeWidthsMatchPixelCoverageAtBothScales() throws {
        for width: CGFloat in [1, 3, 7, 10, 15, 25] {
            for scale: CGFloat in [1, 2] {
                let w = Int(200 * scale), h = Int(80 * scale)
                let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: w, height: h))
                context.scaleBy(x: scale, y: scale)
                let layer = ImageAnnotationLayer(kind: .line, start: CGPoint(x: 20, y: 40),
                    end: CGPoint(x: 180, y: 40), color: .blue, strokeWidth: width)
                ImageAnnotationDrawing.drawVector(layer, bounds: CGRect(x: 0, y: 0, width: 200, height: 80), in: context)
                let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                var coverage: CGFloat = 0
                for y in 0..<h {
                    let index = y * context.bytesPerRow + Int(100 * scale) * 4
                    coverage += (CGFloat(bytes[index + 2]) - CGFloat(bytes[index])) / 255
                }
                XCTAssertEqual(coverage / scale, width, accuracy: 0.02, "\(width) px at \(scale)×")
                let state = ImageAnnotationState(layers: [layer])
                XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: JSONEncoder().encode(state))
                    .validated(in: CGSize(width: 200, height: 80)), state)
            }
        }
    }

    func testTextSizeDoesNotInheritTheLastDrawingStroke() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 1200, height: 900))
        document.begin()
        document.tool = .line
        document.setStrokeWidth(25)
        document.tool = .text
        document.commitGesture(from: CGPoint(x: 100, y: 700), to: .zero)
        document.textEdit?.text = "Text"
        document.commitText()
        let text = try XCTUnwrap(document.state.layers.last)
        XCTAssertLessThan(text.bounds.height, 60, "The default 30 pt font must not become a 125 pt font")
    }

    func testFontSizesKeepStrokeDefaultsPersistAndUndoIndependently() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 2000, height: 2000))
        document.begin()
        document.tool = .line
        document.setStrokeWidth(25)
        document.tool = .text
        XCTAssertEqual(document.fontSize, 30)
        document.commitGesture(from: CGPoint(x: 100, y: 1600), to: .zero)
        document.textEdit?.text = "Ab"
        document.commitText()
        let initial = document.state
        document.tool = .select
        let bounds = try XCTUnwrap(document.state.layers.first).bounds
        document.select(at: CGPoint(x: bounds.midX, y: bounds.midY), tolerance: 0, extending: false)
        for size: CGFloat in [10, 13, 16, 20, 24, 30, 36, 48, 72, 96, 144, 216, 288] {
            document.setFontSize(size)
            XCTAssertEqual(try XCTUnwrap(document.selectedLayer).fontSize, size, accuracy: 0.0001)
            let bytes = try JSONEncoder().encode(document.state)
            let restored = try JSONDecoder().decode(ImageAnnotationState.self, from: bytes).validated(in: document.size)
            XCTAssertEqual(restored, document.state)
        }
        let beforeInvalid = document.state
        document.setFontSize(.nan)
        document.setFontSize(.infinity)
        XCTAssertEqual(document.state, beforeInvalid)
        document.setFontSize(48)
        let sized = document.state
        document.undoManager.undo()
        XCTAssertEqual(document.selectedLayer?.fontSize, 288)
        document.undoManager.redo()
        XCTAssertEqual(document.state, sized)
        document.duplicateSelection()
        XCTAssertEqual(document.selectedLayer?.fontSize, 48)
        document.undoManager.undo()
        let restoredBounds = try XCTUnwrap(document.state.layers.first).bounds
        document.select(at: CGPoint(x: restoredBounds.midX, y: restoredBounds.midY), tolerance: 0, extending: false)
        document.setTextStyle(.outlined)
        XCTAssertEqual(document.selectedLayer?.fontSize, 48)
        document.tool = .line
        XCTAssertEqual(document.strokeWidth, 25)
        document.setStrokeWidth(3)
        document.tool = .text
        XCTAssertEqual(document.fontSize, 48)
        XCTAssertNotEqual(document.state, initial)
    }

    func testTextStyleChoicesMatchTheObservedSevenStyles() {
        XCTAssertEqual(ImageAnnotationTextStyle.choices.map(\.rawValue),
                       ["standard", "rounded", "outline", "mono", "box", "monoBox", "roundedBox"])
    }

    func testOutlinedTextUsesAWhiteOutlineInsteadOfABlackStroke() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 280, height: 180, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let layer = ImageAnnotationLayer(kind: .text, start: CGPoint(x: 20, y: 20),
            end: CGPoint(x: 260, y: 160), color: .red, strokeWidth: 12, text: "Aa Mm", textStyle: .outline)
        ImageAnnotationDrawing.drawVector(layer, bounds: CGRect(x: 0, y: 0, width: 280, height: 180), in: context)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var white = 0, black = 0, red = 0
        for y in 0..<180 {
            for x in 0..<280 {
                let index = y * context.bytesPerRow + x * 4
                guard bytes[index + 3] > 240 else { continue }
                if (0..<3).allSatisfy({ bytes[index + $0] > 240 }) { white += 1 }
                if (0..<3).allSatisfy({ bytes[index + $0] < 20 }) { black += 1 }
                if bytes[index] > 200, bytes[index + 1] < 100, bytes[index + 2] < 120 { red += 1 }
            }
        }
        XCTAssertGreaterThan(white, 20)
        XCTAssertEqual(black, 0)
        XCTAssertGreaterThan(red, 100)
    }

    func testOutlinedGlyphFillSurvivesSmallAndLargeFontSizes() throws {
        func solidRedPixels(_ style: ImageAnnotationTextStyle, size: CGFloat) throws -> Int {
            let width = Int(size * 8 + 20), height = Int(size * 3 + 20)
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let layer = ImageAnnotationLayer(kind: .text, start: CGPoint(x: 10, y: 10),
                end: CGPoint(x: width - 10, y: height - 10), color: .red, strokeWidth: size / 5,
                text: "Aa Mm", textStyle: style)
            ImageAnnotationDrawing.drawVector(layer, bounds: CGRect(x: 0, y: 0, width: width, height: height), in: context)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var count = 0
            for y in 0..<height {
                for x in 0..<width {
                    let index = y * context.bytesPerRow + x * 4
                    if bytes[index] > 200, bytes[index + 1] < 100, bytes[index + 2] < 120, bytes[index + 3] > 240 {
                        count += 1
                    }
                }
            }
            return count
        }
        for size: CGFloat in [10, 30, 60, 288] {
            let plain = try solidRedPixels(.standard, size: size)
            let outlined = try solidRedPixels(.outline, size: size)
            XCTAssertGreaterThan(plain, 0)
            XCTAssertGreaterThanOrEqual(outlined, Int(Double(plain) * 0.95), "\(size) pt must retain its colored glyph fill")
        }
    }

    func testOutlinedTextDoesNotPaintItsTranslucentGlyphFillTwice() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 360, height: 260, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let color = ImageAnnotationColor.custom(red: 248, green: 52, blue: 66, alpha: 128)
        let layer = ImageAnnotationLayer(kind: .text, start: CGPoint(x: 20, y: 20),
            end: CGPoint(x: 340, y: 240), color: color, strokeWidth: 20, text: "█", textStyle: .outline)
        ImageAnnotationDrawing.drawVector(layer, bounds: CGRect(x: 0, y: 0, width: 360, height: 260), in: context)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var maximumColoredAlpha: CGFloat = 0
        for y in 0..<260 {
            for x in 0..<360 {
                let index = y * context.bytesPerRow + x * 4
                let alpha = CGFloat(bytes[index + 3]) / 255
                guard alpha > 0.1,
                      abs(CGFloat(bytes[index]) / (255 * alpha) - 248.0 / 255) < 0.025,
                      abs(CGFloat(bytes[index + 1]) / (255 * alpha) - 52.0 / 255) < 0.025,
                      abs(CGFloat(bytes[index + 2]) / (255 * alpha) - 66.0 / 255) < 0.025 else { continue }
                maximumColoredAlpha = max(maximumColoredAlpha, alpha)
            }
        }
        XCTAssertGreaterThan(maximumColoredAlpha, 0.49)
        XCTAssertLessThan(maximumColoredAlpha, 0.52, "Two fills must not turn 50% opacity into 75% opacity")
    }

    func testTextStyleChangesKeepFontTextIdentityAndUndo() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 1200, height: 900))
        document.begin()
        document.tool = .text
        document.setFontSize(48)
        document.commitGesture(from: CGPoint(x: 100, y: 700), to: .zero)
        document.textEdit?.text = "样式🙂\nAa Mm"
        document.commitText()
        let original = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(original.textStyle, .standard)
        document.tool = .select
        document.select(at: CGPoint(x: original.bounds.midX, y: original.bounds.midY), tolerance: 0, extending: false)
        for style in ImageAnnotationTextStyle.choices {
            let previous = document.state
            document.setTextStyle(style)
            let changed = document.state
            let layer = try XCTUnwrap(changed.layers.first)
            XCTAssertEqual(layer.id, original.id)
            XCTAssertEqual(layer.text, original.text)
            XCTAssertEqual(layer.fontSize, 48)
            XCTAssertEqual(layer.textStyle, style)
            XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: JSONEncoder().encode(changed))
                .validated(in: document.size), changed)
            if changed != previous {
                document.undoManager.undo()
                XCTAssertEqual(document.state, previous)
                document.undoManager.redo()
                XCTAssertEqual(document.state, changed)
            }
        }
    }

    func testBoxAndMonoBoxFollowIndividualLineWidths() throws {
        for style: ImageAnnotationTextStyle in [.box, .monoBox] {
            for color: ImageAnnotationColor in [.red, .white] {
                let document = ImageAnnotationDocument(size: CGSize(width: 400, height: 220))
                document.begin()
                document.tool = .text
                document.color = color
                document.setTextStyle(style)
                document.commitGesture(from: CGPoint(x: 30, y: 180), to: .zero)
                document.textEdit?.text = "MMMM\nI"
                document.commitText()
                let layer = try XCTUnwrap(document.state.layers.first)
                let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 220, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ImageAnnotationDrawing.drawVector(layer, bounds: document.imageBounds, in: context)
                let drawn = try XCTUnwrap(context.makeImage())
                let x = Int(layer.bounds.maxX - 8)
                let first = try pixel(drawn, x: x, y: Int(layer.bounds.maxY - 20))
                let second = try pixel(drawn, x: x, y: Int(layer.bounds.minY + 20))
                XCTAssertGreaterThan(first.alphaComponent, 0.9, "\(style) \(color)")
                XCTAssertLessThan(second.alphaComponent, 0.3, "The short second line must not get a full-width box")
                if color == .white {
                    XCTAssertLessThan(first.redComponent, 0.02)
                } else {
                    XCTAssertGreaterThan(first.redComponent, 0.9)
                    XCTAssertGreaterThan(first.greenComponent, 0.85)
                }
            }
        }
    }

    func testSavedLabelsKeepTheirBackgroundWhenTooSmallForText() throws {
        for style: ImageAnnotationTextStyle in [.darkLabel, .lightLabel, .colorLabel] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let layer = ImageAnnotationLayer(kind: .text, start: CGPoint(x: 10, y: 10),
                end: CGPoint(x: 14, y: 14), color: .red, strokeWidth: 6, text: "小", textStyle: style)
            ImageAnnotationDrawing.drawVector(layer, bounds: CGRect(x: 0, y: 0, width: 24, height: 24), in: context)
            let center = try pixel(XCTUnwrap(context.makeImage()), x: 12, y: 12)
            XCTAssertGreaterThan(center.alphaComponent, 0.9, style.rawValue)
        }
    }

    func testSavedLegacyTextStylesRemainReadableEditableAndKeepTheOriginalImage() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("saved-text.png")
        let original = try png(width: 600, height: 600)
        try original.write(to: path)
        let fixture = Data("""
        {"layers":[
          {"id":"00000000-0000-0000-0000-000000000001","kind":"text","start":[20,20],"end":[280,75],"color":"red","strokeWidth":6,"text":"旧粗体🙂","via":[],"textStyle":"bold"},
          {"id":"00000000-0000-0000-0000-000000000002","kind":"text","start":[20,90],"end":[280,145],"color":"red","strokeWidth":6,"text":"旧标准🙂","via":[],"textStyle":"plain"},
          {"id":"00000000-0000-0000-0000-000000000003","kind":"text","start":[20,160],"end":[280,215],"color":"red","strokeWidth":6,"text":"旧等宽🙂","via":[],"textStyle":"monospaced"},
          {"id":"00000000-0000-0000-0000-000000000004","kind":"text","start":[20,230],"end":[280,285],"color":"red","strokeWidth":6,"text":"旧描边🙂","via":[],"textStyle":"outlined"},
          {"id":"00000000-0000-0000-0000-000000000005","kind":"text","start":[20,300],"end":[280,355],"color":"red","strokeWidth":6,"text":"旧黑底🙂","via":[],"textStyle":"darkLabel"},
          {"id":"00000000-0000-0000-0000-000000000006","kind":"text","start":[20,370],"end":[280,425],"color":"red","strokeWidth":6,"text":"旧白底🙂","via":[],"textStyle":"lightLabel"},
          {"id":"00000000-0000-0000-0000-000000000007","kind":"text","start":[20,440],"end":[280,495],"color":"red","strokeWidth":6,"text":"旧色底🙂","via":[],"textStyle":"colorLabel"},
          {"id":"00000000-0000-0000-0000-000000000008","kind":"text","start":[20,510],"end":[280,565],"color":"red","strokeWidth":6,"text":"旧默认🙂","via":[]}
        ]}
        """.utf8)
        let version = WorkspaceFileVersion(data: original)
        let record: [String: Any] = ["schema": 1, "sourceSHA256": version.sha256,
            "sourceBytes": version.byteCount, "pixelSize": [600, 600],
            "annotations": try JSONSerialization.jsonObject(with: fixture)]
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]).write(to: sidecar)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        let styles = ["bold", "plain", "monospaced", "outlined", "darkLabel", "lightLabel", "colorLabel"]
        XCTAssertEqual(document.state.layers.compactMap { $0.textStyle?.rawValue }, styles)
        XCTAssertTrue(document.state.layers.allSatisfy { $0.text.contains("🙂") })
        let before = try await file.annotatedImageData(request: file.fileContentRevision,
            options: .init(width: 600, height: 600))
        document.begin()
        XCTAssertNil(document.state.layers.last?.textStyle)
        document.editSelectedText(at: CGPoint(x: 100, y: 535))
        XCTAssertEqual(document.textEdit?.id, document.state.layers.last?.id)
        document.textEdit?.text = "仍可编辑🙂"
        document.commitText()
        await file.save()
        XCTAssertFalse(file.isDirty)
        let reopened = try await open(path)
        defer { reopened.retireContent() }
        let restored = try XCTUnwrap(reopened.imageAnnotations)
        XCTAssertEqual(restored.state.layers.compactMap { $0.textStyle?.rawValue }, styles)
        XCTAssertEqual(restored.state.layers.last?.text, "仍可编辑🙂")
        XCTAssertNil(restored.state.layers.last?.textStyle, "An omitted saved style must not become the new Standard style")
        let after = try await reopened.annotatedImageData(request: reopened.fileContentRevision,
            options: .init(width: 600, height: 600))
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testUnifiedArrowMidpointAndDirectionUndoIndependently() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 800, height: 600))
        document.begin()
        let start = CGPoint(x: 100, y: 200), end = CGPoint(x: 600, y: 200)
        let center = CGPoint(x: 350, y: 200), bentPoint = CGPoint(x: 350, y: 280)
        document.tool = .arrow
        document.commitGesture(from: start, to: end)
        let original = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(original.arrowDirection, .end)
        XCTAssertNil(original.arrowStyle)
        XCTAssertNil(original.curveOffset)
        let straight = document.state
        document.tool = .select
        document.select(at: center, tolerance: 0, extending: false)
        XCTAssertTrue(document.canEditArrowDirection)
        let grip = try XCTUnwrap(document.grip(at: center, tolerance: 0))
        guard case .curve(let id) = grip else { return XCTFail("A straight arrow already has a bend grip") }
        XCTAssertEqual(id, original.id)

        document.commitGrip(grip, to: center, constrained: false)
        XCTAssertEqual(document.state, straight)
        document.undoManager.undo()
        XCTAssertTrue(document.state.isEmpty, "An unmoved grip must not consume an Undo step")
        document.undoManager.redo()
        XCTAssertEqual(document.state, straight)
        document.select(at: center, tolerance: 0, extending: false)
        document.commitGrip(grip, to: bentPoint, constrained: false)
        let curved = document.state
        let bend = try XCTUnwrap(document.selectedLayer)
        XCTAssertEqual(bend.arrowDirection, .end)
        XCTAssertEqual(bend.curveOffset, CGPoint(x: 0, y: 80))
        XCTAssertTrue(bend.hit(bentPoint, tolerance: 0))
        XCTAssertFalse(bend.hit(center, tolerance: 0))

        document.setArrowDirection(.both)
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
        XCTAssertEqual(document.selectedLayer?.curveOffset, bend.curveOffset)
        XCTAssertEqual(document.selectedLayer?.id, id)
        document.undoManager.undo()
        XCTAssertEqual(document.state, curved)
        document.undoManager.redo()
        let both = document.state
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
        document.commitGrip(grip, to: CGPoint(x: center.x + 25, y: center.y + 1.5),
                            constrained: false, straightSnap: 2)
        XCTAssertNil(document.selectedLayer?.curveOffset)
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
        document.undoManager.undo()
        XCTAssertEqual(document.state, both)
        let bytes = try JSONEncoder().encode(both)
        XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: bytes)
            .validated(in: document.size), both)

        let endGrip = try XCTUnwrap(document.grip(at: end, tolerance: 0))
        document.commitGrip(endGrip, to: CGPoint(x: 600, y: 140), constrained: false)
        XCTAssertEqual(document.selectedLayer?.arrowCurvePoint, CGPoint(x: 350, y: 250))
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
        document.duplicateSelection()
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
        XCTAssertEqual(document.selectedLayer?.curveOffset, bend.curveOffset)

        document.tool = .arrow
        XCTAssertEqual(document.arrowDirection, .end, "An existing arrow must not change the tool's default")
        document.setArrowDirection(.start)
        document.commitGesture(from: CGPoint(x: 100, y: 400), to: CGPoint(x: 600, y: 400))
        XCTAssertEqual(document.state.layers.last?.arrowDirection, .start)
        XCTAssertNil(document.state.layers.last?.curveOffset)
        XCTAssertEqual(document.state.layers.first?.arrowDirection, .both)
    }

    func testShortArrowChoosesTheNearestGripFromOverlappingHitRegions() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 120, height: 100))
        let start = CGPoint(x: 30, y: 45)
        let end = CGPoint(x: 42, y: 45)
        let midpoint = CGPoint(x: 36, y: 45)
        add(.arrow, to: document, from: start, to: end)
        document.tool = .select
        document.select(at: midpoint, tolerance: 0, extending: false)
        let id = try XCTUnwrap(document.selectedLayer?.id)
        let centerGrip = try XCTUnwrap(document.grip(at: midpoint, tolerance: 7))
        guard case .curve(let selectedID) = centerGrip else {
            return XCTFail("A 12-point arrow's exact midpoint must reach its curve grip, not an endpoint")
        }
        XCTAssertEqual(selectedID, id)
        for (isStart, point) in [(true, start), (false, end)] {
            let endGrip = try XCTUnwrap(document.grip(at: point, tolerance: 7))
            guard case .endpoint(let selectedID, let start) = endGrip else {
                return XCTFail("The end grip must still win when clicking directly on it")
            }
            XCTAssertEqual(selectedID, id)
            XCTAssertEqual(start, isStart)
        }
        document.commitGrip(centerGrip, to: CGPoint(x: 36, y: 57), constrained: false)
        XCTAssertEqual(document.selectedLayer?.start, start)
        XCTAssertEqual(document.selectedLayer?.end, end)
        XCTAssertEqual(document.selectedLayer?.arrowCurvePoint, CGPoint(x: 36, y: 57))
    }

    func testDraggedArrowTipKeepsBendReachableAtTheImageBoundary() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 120, height: 100))
        let start = CGPoint(x: 12, y: 14), end = CGPoint(x: 80, y: 14)
        let midpoint = CGPoint(x: 46, y: 14)
        add(.arrow, to: document, from: start, to: end)
        document.tool = .select
        document.select(at: midpoint, tolerance: 0, extending: false)
        let bend = try XCTUnwrap(document.grip(at: midpoint, tolerance: 0))
        document.commitGrip(bend, to: CGPoint(x: 46, y: 96), constrained: false)
        document.setArrowDirection(.both)
        let beforeEndpointDrag = document.state
        let terminal = try XCTUnwrap(document.grip(at: end, tolerance: 0))
        let target = CGPoint(x: 96, y: 92)
        document.commitGrip(terminal, to: target, constrained: false)
        let moved = try XCTUnwrap(document.selectedLayer)
        XCTAssertEqual(moved.end, target)
        XCTAssertEqual(moved.arrowCurvePoint.y, 100,
                       "The endpoint can move while keeping the bend handle inside reach")
        let reachable = CGPoint(x: moved.arrowCurvePoint.x, y: 99)
        let grip = try XCTUnwrap(document.grip(at: reachable, tolerance: 2))
        guard case .curve(let selectedID) = grip else { return XCTFail("The bend must remain draggable from inside") }
        XCTAssertEqual(selectedID, moved.id)
        let edgeState = document.state
        document.undoManager.undo()
        XCTAssertEqual(document.state, beforeEndpointDrag)
        document.undoManager.redo()
        XCTAssertEqual(document.state, edgeState)
        document.moveSelection(by: CGPoint(x: 0, y: 8))
        XCTAssertEqual(document.state, edgeState, "Translating the shape must also leave its bend handle reachable")
        document.commitGrip(grip, to: moved.arrowChordMidpoint, constrained: false)
        XCTAssertNil(document.selectedLayer?.curveOffset)
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
    }

    func testUnifiedArrowHeadsAreFilledOnOnlyTheChosenEnds() throws {
        for direction in ImageAnnotationArrowDirection.allCases {
            let layer = ImageAnnotationLayer(kind: .arrow, start: CGPoint(x: 40, y: 100),
                end: CGPoint(x: 260, y: 100), color: .custom(red: 248, green: 52, blue: 66, alpha: 128),
                strokeWidth: 5, arrowDirection: direction)
            let path = try XCTUnwrap(layer.nativeArrowPath)
            let atStart = CGPoint(x: 54, y: 105), atEnd = CGPoint(x: 246, y: 105)
            XCTAssertEqual(path.contains(atStart), direction != .end)
            XCTAssertEqual(path.contains(atEnd), direction != .start)
            XCTAssertEqual(layer.hit(atStart, tolerance: 0), direction != .end)
            XCTAssertEqual(layer.hit(atEnd, tolerance: 0), direction != .start)
            XCTAssertTrue(path.contains(CGPoint(x: 150, y: 100)), "All directions use one shaft geometry")
            XCTAssertFalse(path.contains(CGPoint(x: 150, y: 105)))
        }
    }

    func testArrowPathsShareVisibleGeometryHitTestingAndSingleAlphaComposition() throws {
        var output: Set<Data> = []
        for style in ImageAnnotationArrowStyle.allCases {
            let layer = ImageAnnotationLayer(kind: .arrow, start: CGPoint(x: 40, y: 120),
                end: CGPoint(x: 260, y: 120), color: .custom(red: 248, green: 52, blue: 66, alpha: 128),
                strokeWidth: 7, arrowStyle: style)
            let path = try XCTUnwrap(layer.nativeArrowPath)
            XCTAssertTrue(path.contains(CGPoint(x: 150, y: 120)))
            XCTAssertTrue(layer.hit(CGPoint(x: 150, y: 120), tolerance: 0))
            XCTAssertFalse(layer.hit(CGPoint(x: 150, y: 170), tolerance: 0))
            XCTAssertTrue(layer.hitBounds.contains(path.boundingBoxOfPath))
            let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ImageAnnotationDrawing.drawVector(layer, bounds: CGRect(x: 0, y: 0, width: 320, height: 240), in: context)
            let pixels = Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * 240)
            XCTAssertTrue(output.insert(pixels).inserted, style.rawValue)
            let rgba = [UInt8](pixels)
            let maximumAlpha = stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }.max() ?? 0
            XCTAssertGreaterThan(maximumAlpha, 0)
            XCTAssertLessThanOrEqual(maximumAlpha, 128,
                                     "Head and shaft must not paint 50% alpha twice")
            let image = try XCTUnwrap(context.makeImage())
            let sample = XCTAttachment(image: NSImage(cgImage: image, size: CGSize(width: 320, height: 240)))
            sample.name = "Arrow style pixels: " + style.rawValue
            sample.lifetime = .keepAlways
            add(sample)
        }
        let standard = ImageAnnotationLayer(kind: .arrow, start: .zero, end: CGPoint(x: 220, y: 0),
            color: .red, strokeWidth: 7, arrowStyle: .standard)
        var fancy = standard
        fancy.arrowStyle = .fancy
        XCTAssertTrue(standard.hit(CGPoint(x: 20, y: 1.3), tolerance: 0))
        XCTAssertFalse(fancy.hit(CGPoint(x: 20, y: 1.3), tolerance: 0))
        XCTAssertTrue(fancy.hit(CGPoint(x: 180, y: 19.5), tolerance: 0))
        XCTAssertFalse(standard.hit(CGPoint(x: 180, y: 19.5), tolerance: 0))
        for width: CGFloat in [1, 7, 25, 128] {
            for length: CGFloat in [1, 20, 200] {
                for angle in stride(from: 0.0, to: .pi * 2, by: .pi / 4) {
                    for style in ImageAnnotationArrowStyle.allCases {
                        let layer = ImageAnnotationLayer(kind: .arrow, start: CGPoint(x: 300, y: 300),
                            end: CGPoint(x: 300 + cos(angle) * length, y: 300 + sin(angle) * length),
                            color: .red, strokeWidth: width, arrowStyle: style)
                        if hypot(layer.end.x - layer.start.x, layer.end.y - layer.start.y) < 1 {
                            XCTAssertNil(layer.nativeArrowPath)
                            continue
                        }
                        let box = try XCTUnwrap(layer.nativeArrowPath).boundingBoxOfPath
                        XCTAssertTrue([box.minX, box.minY, box.maxX, box.maxY].allSatisfy(\.isFinite))
                        XCTAssertFalse(box.isEmpty)
                    }
                }
            }
        }
    }

    func testMaximumArrowLayerRegionRemainsRenderable() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2048, height: 1536, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2048, height: 1536))
        let image = try XCTUnwrap(context.makeImage())
        let poster = RasterDetail.Patch(image: image, rect: CGRect(x: 0, y: 0, width: 2048, height: 1536))
        let layers = (0..<ImageAnnotationState.maximumLayers).map { index in
            let directions = ImageAnnotationArrowDirection.allCases
            let x = CGFloat(index % 32) * 20 + 2, y = CGFloat(index / 32) * 11 + 4
            return ImageAnnotationLayer(kind: .arrow, start: CGPoint(x: x, y: y), end: CGPoint(x: x + 14, y: y),
                color: .red, strokeWidth: 2, arrowDirection: directions[index % directions.count],
                curveOffset: index.isMultiple(of: 2) ? CGPoint(x: 0, y: 3) : nil)
        }
        let state = try ImageAnnotationState(layers: layers).validated(in: poster.rect.size)
        var milliseconds: [Double] = []
        for cycle in 0..<35 {
            let start = ContinuousClock.now
            let patch = try await ImageAnnotationDrawing.preview(state, poster: poster, detail: nil,
                region: CGRect(x: 0, y: 0, width: 640, height: 360), scale: 1)
            let elapsed = (ContinuousClock.now - start).components
            XCTAssertEqual(patch.image.width, 640)
            XCTAssertEqual(patch.image.height, 360)
            if cycle >= 5 {
                milliseconds.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
            }
        }
        milliseconds.sort()
        print("ANNOTATION_ARROWS layers=1024 region=640x360 samples=30 median_ms=\(milliseconds[15]) p95_ms=\(milliseconds[28])")
    }

    func testArrowMetadataRejectsInvalidOffsetsAndKeepsLegacyArrows() throws {
        let size = CGSize(width: 800, height: 600)
        let fixture = Data("""
        {"layers":[
          {"id":"10000000-0000-0000-0000-000000000001","kind":"arrow","start":[20,20],"end":[200,50],"color":"red","strokeWidth":3,"text":"","via":[]},
          {"id":"10000000-0000-0000-0000-000000000002","kind":"openArrow","start":[20,120],"end":[200,150],"color":"red","strokeWidth":3,"text":"","via":[]},
          {"id":"10000000-0000-0000-0000-000000000003","kind":"doubleArrow","start":[20,220],"end":[200,250],"color":"red","strokeWidth":3,"text":"","via":[]},
          {"id":"10000000-0000-0000-0000-000000000004","kind":"curvedArrow","start":[20,320],"end":[200,350],"color":"red","strokeWidth":3,"text":"","via":[]}
        ]}
        """.utf8)
        let old = try JSONDecoder().decode(ImageAnnotationState.self, from: fixture).validated(in: size)
        XCTAssertEqual(old.layers.map(\.kind), [.arrow, .openArrow, .doubleArrow, .curvedArrow])
        XCTAssertTrue(old.layers.allSatisfy {
            $0.arrowStyle == nil && $0.arrowDirection == nil && $0.curveOffset == nil && $0.nativeArrowPath == nil
        })
        XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: JSONEncoder().encode(old)), old)
        let legacyCurve = try XCTUnwrap(old.layers.last)
        let document = ImageAnnotationDocument(size: size, state: old)
        document.begin()
        document.select(at: legacyCurve.arrowCurvePoint, tolerance: 0, extending: false)
        XCTAssertEqual(document.selectedLayer?.id, legacyCurve.id)
        let grip = try XCTUnwrap(document.grip(at: legacyCurve.arrowCurvePoint, tolerance: 0))
        guard case .curve(let id) = grip else {
            return XCTFail("A restored curved arrow's control remains on the rendered shaft")
        }
        XCTAssertEqual(id, legacyCurve.id)
        XCTAssertEqual(document.state, old, "Opening or selecting legacy ink must not rewrite or convert it")
        document.setArrowDirection(.both)
        XCTAssertEqual(document.selectedLayer?.arrowDirection, .both)
        XCTAssertEqual(document.selectedLayer?.arrowCurvePoint, legacyCurve.arrowCurvePoint)
        XCTAssertEqual(document.state.layers.dropLast(), old.layers.dropLast())
        document.undoManager.undo()
        XCTAssertEqual(document.state, old)
        var layer = ImageAnnotationLayer(kind: .arrow, start: CGPoint(x: 20, y: 20),
            end: CGPoint(x: 200, y: 20), color: .red, strokeWidth: 3, arrowStyle: .curved)
        for offset in [CGPoint(x: CGFloat.infinity, y: 0), CGPoint(x: 0, y: CGFloat.nan), CGPoint(x: 801, y: 0)] {
            layer.curveOffset = offset
            XCTAssertThrowsError(try ImageAnnotationState(layers: [layer]).validated(in: size))
        }
        layer.curveOffset = CGPoint(x: 0, y: 30)
        layer.arrowStyle = .standard
        XCTAssertThrowsError(try ImageAnnotationState(layers: [layer]).validated(in: size))
        layer.curveOffset = nil
        layer.kind = .rectangle
        XCTAssertThrowsError(try ImageAnnotationState(layers: [layer]).validated(in: size))
        layer.kind = .arrow
        layer.end = CGPoint(x: 20.1, y: 20)
        XCTAssertThrowsError(try ImageAnnotationState(layers: [layer]).validated(in: size))
        layer.end = CGPoint(x: 200, y: 20)
        layer.arrowStyle = .curved
        layer.curveOffset = CGPoint(x: 0, y: 30)
        layer.mapPoints(from: CGRect(x: 0, y: 0, width: 400, height: 300),
                        to: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(layer.curveOffset, CGPoint(x: 0, y: 60))
    }

    func testEmptySelectionDoesNotOfferAnnotationColor() {
        let document = ImageAnnotationDocument(size: CGSize(width: 160, height: 120))
        document.begin()
        XCTAssertFalse(document.canEditColor)
        document.tool = .rectangle
        XCTAssertTrue(document.canEditColor)
        document.commitGesture(from: CGPoint(x: 20, y: 25), to: CGPoint(x: 60, y: 60))
        document.tool = .select
        XCTAssertFalse(document.canEditColor)
        document.select(at: CGPoint(x: 40, y: 40), tolerance: 0, extending: false)
        XCTAssertTrue(document.canEditColor)
        document.select(at: CGPoint(x: 150, y: 110), tolerance: 0, extending: false)
        XCTAssertFalse(document.canEditColor)
    }

    func testStyleControlsUseTheCommonCapabilitiesOfEverySelectedLayer() {
        let noColor: Set<ImageAnnotationTool> = [.select, .crop, .blur, .pixelate, .spotlight, .blackout]
        let noWidth: Set<ImageAnnotationTool> = [.select, .crop, .text, .filledRectangle, .highlight, .spotlight,
                                                 .blackout, .blur, .pixelate]
        let document = ImageAnnotationDocument(size: CGSize(width: 160, height: 120))
        document.begin()
        for tool in ImageAnnotationTool.allCases {
            document.tool = tool
            XCTAssertEqual(document.canEditColor, !noColor.contains(tool), tool.rawValue)
            XCTAssertEqual(document.canEditStrokeWidth, !noWidth.contains(tool), tool.rawValue)
            XCTAssertEqual(document.canEditTextStyle, tool == .text, tool.rawValue)
        }
        document.tool = .select
        add(.rectangle, to: document, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 40, y: 40))
        add(.highlight, to: document, from: CGPoint(x: 70, y: 10), to: CGPoint(x: 100, y: 40))
        add(.blackout, to: document, from: CGPoint(x: 120, y: 10), to: CGPoint(x: 150, y: 40))
        document.tool = .select
        document.select(at: CGPoint(x: 20, y: 20), tolerance: 0, extending: false)
        XCTAssertTrue(document.canEditColor)
        XCTAssertTrue(document.canEditStrokeWidth)
        document.select(at: CGPoint(x: 80, y: 20), tolerance: 0, extending: true)
        XCTAssertTrue(document.canEditColor)
        XCTAssertFalse(document.canEditStrokeWidth)
        document.color = .blue
        XCTAssertEqual(Array(document.state.layers.prefix(2)).map(\.color), [.blue, .blue])
        document.select(at: CGPoint(x: 130, y: 20), tolerance: 0, extending: true)
        XCTAssertFalse(document.canEditColor)
        XCTAssertFalse(document.canEditStrokeWidth)
        document.removeSelection()
        XCTAssertFalse(document.canEditColor)
        XCTAssertFalse(document.canEditStrokeWidth)
        XCTAssertFalse(document.canEditTextStyle)
    }

    func testSelectionGripColorWidthMoveAndDuplicateShareUndo() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 160, height: 120))
        add(.rectangle, to: document, from: CGPoint(x: 20, y: 25), to: CGPoint(x: 60, y: 60))
        document.tool = .select
        document.select(at: CGPoint(x: 40, y: 40), tolerance: 0, extending: false)
        let rectangle = try XCTUnwrap(document.selectedLayer)
        let grip = try XCTUnwrap(document.grip(at: rectangle.end, tolerance: 2))
        document.commitGrip(grip, to: CGPoint(x: 80, y: 95), constrained: false)
        XCTAssertEqual(document.selectedLayer?.bounds, CGRect(x: 20, y: 25, width: 60, height: 70))
        document.color = .blue
        document.setStrokeWidth(6)
        XCTAssertEqual(document.selectedLayer?.color, .blue)
        XCTAssertEqual(document.selectedLayer?.strokeWidth, 6)
        document.moveSelection(by: CGPoint(x: 10, y: -10))
        XCTAssertEqual(document.selectedLayer?.bounds.origin, CGPoint(x: 30, y: 15))
        let beforeCopy = document.state
        document.duplicateSelection()
        XCTAssertEqual(document.state.layers.count, 2)
        XCTAssertNotEqual(document.selectedLayer?.id, rectangle.id)
        XCTAssertEqual(document.selectedLayer?.color, .blue)
        document.undoManager.undo()
        XCTAssertEqual(document.state, beforeCopy)
        for _ in 0..<4 { document.undoManager.undo() }
        XCTAssertEqual(document.state.layers, [rectangle])

        add(.arrow, to: document, from: CGPoint(x: 10, y: 20), to: CGPoint(x: 50, y: 20))
        document.tool = .select
        document.select(at: CGPoint(x: 30, y: 20), tolerance: 0, extending: false)
        let tail = try XCTUnwrap(document.grip(at: CGPoint(x: 10, y: 20), tolerance: 2))
        document.commitGrip(tail, to: CGPoint(x: 7, y: 30), constrained: false)
        XCTAssertEqual(document.selectedLayer?.start, CGPoint(x: 7, y: 30))
        XCTAssertEqual(document.selectedLayer?.end, CGPoint(x: 50, y: 20))
    }

    func testAllToolsShareOrientedCoordinatesAndOneUndoStack() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 600, height: 400))
        document.begin()
        let start = CGPoint(x: 20, y: 30), end = CGPoint(x: 200, y: 160)
        for tool in [ImageAnnotationTool.arrow, .rectangle, .ellipse, .number, .blur, .pixelate, .crop] {
            add(tool, to: document, from: start, to: end)
        }
        add(.text, to: document, from: CGPoint(x: 240, y: 300), to: end)
        document.textEdit?.text = "中文标注🙂"
        document.commitText()
        let completed = document.state
        XCTAssertEqual(completed.layers.map(\.kind), [.arrow, .rectangle, .ellipse, .number, .blur, .pixelate, .text])
        XCTAssertEqual(completed.crop, CGRect(x: 20, y: 30, width: 180, height: 130))
        XCTAssertEqual(completed.layers.last?.text, "中文标注🙂")
        XCTAssertNil(document.textError)
        XCTAssertTrue(document.isDirty)
        for _ in 0..<8 { document.undoManager.undo() }
        XCTAssertTrue(document.state.isEmpty)
        XCTAssertFalse(document.isDirty)
        for _ in 0..<8 { document.undoManager.redo() }
        XCTAssertEqual(document.state, completed)
        document.tool = .select
        document.select(at: CGPoint(x: 100, y: 100), tolerance: 0, extending: false)
        XCTAssertEqual(document.selection, [completed.layers[5].id], "Topmost layer wins an overlap")
        let label = try XCTUnwrap(completed.layers.last).bounds
        document.select(at: CGPoint(x: label.midX, y: label.midY), tolerance: 0, extending: true)
        XCTAssertEqual(document.selection.count, 2)
        let before = document.state
        document.commitGesture(from: CGPoint(x: 100, y: 100), to: CGPoint(x: -3000, y: 4000))
        XCTAssertNotEqual(document.state, before)
        XCTAssertNoThrow(try document.state.validated(in: document.size))
        document.undoManager.undo()
        XCTAssertEqual(document.state, before)
        document.cancel()
        XCTAssertTrue(document.state.isEmpty)
        XCTAssertFalse(document.isEditing)
        XCTAssertFalse(document.isDirty)
    }

    func testPenBendsHitOnlyTheStrokeAndMoveWithNativeUndo() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 160, height: 120))
        document.begin()
        document.tool = .pen
        let start = CGPoint(x: 120, y: 24), bend = CGPoint(x: 96, y: 64), end = CGPoint(x: 120, y: 96)
        let pending = document.proposedGesture(from: start, to: end, via: [start, bend, bend, end])
        XCTAssertTrue(document.state.isEmpty, "Preview should not register an edit")
        XCTAssertEqual(pending.layers.first?.via, [bend])
        document.commitGesture(from: start, to: end, via: [bend])
        let ink = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(ink.bounds, CGRect(x: 96, y: 24, width: 24, height: 72))
        XCTAssertTrue(ink.hit(bend, tolerance: 0))
        XCTAssertFalse(ink.hit(CGPoint(x: 116, y: 64), tolerance: 0), "Do not hit empty space inside the bounds")

        document.undoManager.undo()
        XCTAssertTrue(document.state.isEmpty, "The complete stroke is one undo action")
        document.undoManager.redo()
        XCTAssertEqual(document.state.layers, [ink])
        document.tool = .select
        document.select(at: bend, tolerance: 0, extending: false)
        document.commitGesture(from: bend, to: CGPoint(x: 1000, y: -1000))
        let moved = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(moved.start, CGPoint(x: 160, y: 0))
        XCTAssertEqual(moved.via, [CGPoint(x: 136, y: 40)])
        XCTAssertEqual(moved.end, CGPoint(x: 160, y: 72))
        document.undoManager.undo()
        XCTAssertEqual(document.state.layers, [ink])

        document.tool = .pen
        let edge = CGPoint(x: 5, y: 6)
        document.commitGesture(from: edge, to: edge)
        let dot = try XCTUnwrap(document.state.layers.last)
        XCTAssertTrue(dot.hit(edge, tolerance: 0))
        XCTAssertFalse(dot.hit(CGPoint(x: 7, y: 6), tolerance: 0))
        document.commitGesture(from: edge, to: edge, via: [CGPoint(x: CGFloat.infinity, y: 0)])
        XCTAssertEqual(document.state.layers.last, dot, "Nonfinite path samples must not enter the document")
        let loopOrigin = CGPoint(x: 15, y: 12)
        document.commitGesture(from: loopOrigin, to: loopOrigin, via: [CGPoint(x: -1, y: 120.5)])
        let loop = try XCTUnwrap(document.state.layers.last)
        let corner = CGPoint(x: 0, y: 120)
        XCTAssertEqual(loop.via, [corner], "A stroke returning to its origin still keeps its intermediate samples")
        XCTAssertTrue(loop.hit(corner, tolerance: 0))
        document.tool = .select
        document.select(at: edge, tolerance: 0, extending: false)
        document.select(at: bend, tolerance: 0, extending: true)
        XCTAssertEqual(document.selection, [dot.id, ink.id])
        document.commitGesture(from: bend, to: CGPoint(x: 1000, y: 1000))
        XCTAssertEqual(document.state.layers[1].start, CGPoint(x: 45, y: 30))
        XCTAssertEqual(document.state.layers.last, loop, "Only the selected paths move")
        document.cancel()
        XCTAssertTrue(document.state.isEmpty)
    }

    func testFreehandPathPointBudgetsAndMalformedGeometry() throws {
        let size = CGSize(width: 160, height: 120)
        let start = CGPoint(x: 20, y: 10), end = CGPoint(x: 7, y: 13)
        let maximumIntermediate = ImageAnnotationLayer.maximumStrokePoints - 2
        let points = (0..<maximumIntermediate).map { CGPoint(x: 30, y: $0.isMultiple(of: 2) ? 48 : 50) }
        func layer(_ kind: ImageAnnotationLayer.Kind = .pen, via: [CGPoint]) -> ImageAnnotationLayer {
            .init(kind: kind, start: start, end: end, color: .red, strokeWidth: 2, via: via)
        }
        let full = (0..<(ImageAnnotationState.maximumStrokePoints / ImageAnnotationLayer.maximumStrokePoints))
            .map { layer($0.isMultiple(of: 2) ? .pen : .freehandHighlighter, via: points) }
        XCTAssertNoThrow(try ImageAnnotationState(layers: full).validated(in: size))
        for layers in [
            full + [layer(via: [start])],
            [layer(via: points + [start])],
            [layer(.freehandHighlighter, via: points + [start])],
            [layer(.freehandHighlighter, via: [CGPoint(x: -1, y: 0)])],
            [layer(via: [CGPoint(x: 0, y: CGFloat.nan)])],
            [layer(.rectangle, via: [start])],
        ] {
            XCTAssertThrowsError(try ImageAnnotationState(layers: layers).validated(in: size))
        }

        let document = ImageAnnotationDocument(size: size)
        document.begin()
        document.tool = .pen
        document.commitGesture(from: start, to: end, via: points + [start])
        XCTAssertTrue(document.state.isEmpty)
        document.commitGesture(from: start, to: end, via: points)
        XCTAssertEqual(document.state.layers.first?.via.count, maximumIntermediate)
        let maxedDocument = ImageAnnotationDocument(size: size, state: .init(layers: full))
        maxedDocument.begin()
        for tool: ImageAnnotationTool in [.pen, .freehandHighlighter] {
            maxedDocument.tool = tool
            XCTAssertEqual(maxedDocument.proposedGesture(from: start, to: end).layers.count, full.count)
        }
    }

    func testPenReopensCurrentSidecarAndPreservesBentPixelsInCopyAndExport() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("pen.png")
        let original = try png()
        try original.write(to: path)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let version = WorkspaceFileVersion(data: original)
        let earlier = try await ImageAnnotationSidecar.encode(.init(layers: [
            .init(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 20, y: 20),
                  color: .blue, strokeWidth: 2)
        ]), version: version, size: CGSize(width: 160, height: 120))
        try earlier.write(to: sidecar)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        XCTAssertEqual(document.state.layers.map(\.kind), [.rectangle])
        document.begin()
        document.tool = .pen
        document.commitGesture(from: CGPoint(x: 120, y: 24), to: CGPoint(x: 120, y: 96),
                               via: [CGPoint(x: 96, y: 64)])
        document.commitGesture(from: CGPoint(x: 137.5, y: 48.5), to: CGPoint(x: 137.5, y: 48.5))
        add(.crop, to: document, from: CGPoint(x: 90, y: 15), to: CGPoint(x: 150, y: 105))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try await file.copyAnnotatedImage(request: file.fileContentRevision, to: pasteboard)
        XCTAssertEqual(try Data(contentsOf: sidecar), earlier, "Copy keeps the earlier saved document")
        let copied = try image(XCTUnwrap(pasteboard.data(forType: .png)))

        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let saved = try Data(contentsOf: sidecar)
        let reopened = try await open(path)
        defer { reopened.retireContent() }
        XCTAssertEqual(reopened.imageAnnotations?.state, document.state)
        let output = root.appendingPathComponent("pen-export.png")
        try await reopened.exportAnnotatedImage(request: reopened.fileContentRevision,
            options: .init(width: 60, height: 90), to: output)
        let exported = try image(Data(contentsOf: output))
        for result in [copied, exported] {
            XCTAssertEqual(result.width, 60)
            XCTAssertEqual(result.height, 90)
            for (x, y) in [(6, 49), (17, 29), (18, 65), (47, 33)] {
                let ink = try pixel(result, x: x, y: y)
                XCTAssertGreaterThan(ink.redComponent - ink.greenComponent, 0.5)
                XCTAssertGreaterThan(ink.alphaComponent, 0.5)
            }
            XCTAssertLessThan(try pixel(result, x: 30, y: 49).alphaComponent, 0.01,
                              "Do not draw a straight line between the first and last points")
        }
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), saved)
    }

    func testSaveReopenUndoAndExportNeverChangeTheOriginalBytes() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("原图.png")
        let original = try png()
        try original.write(to: path)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        XCTAssertTrue(file.canAnnotateImage)
        XCTAssertFalse(file.isDirty)
        await file.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        add(.arrow, to: document, from: CGPoint(x: 8, y: 10), to: CGPoint(x: 45, y: 45))
        XCTAssertTrue(file.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        document.cancel()
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        add(.rectangle, to: document, from: CGPoint(x: 85, y: 20), to: CGPoint(x: 140, y: 90))
        add(.pixelate, to: document, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 75, y: 120))
        add(.crop, to: document, from: CGPoint(x: 16, y: 10), to: CGPoint(x: 156, y: 110))
        let state = document.state
        let version = WorkspaceFileVersion(data: original)
        XCTAssertTrue(PaneContent.file(file).isDirty)
        await file.save()
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), original)
        let saved = try Data(contentsOf: sidecar)
        XCTAssertEqual(try ImageAnnotationSidecar.decode(saved, version: version, size: document.size), state)
        let reopened = try await open(path)
        defer { reopened.retireContent() }
        let restored = try XCTUnwrap(reopened.imageAnnotations)
        XCTAssertEqual(restored.state, state)
        XCTAssertFalse(restored.isDirty)
        add(.ellipse, to: restored, from: CGPoint(x: 95, y: 40), to: CGPoint(x: 120, y: 75))
        restored.undoManager.undo()
        XCTAssertFalse(reopened.isDirty)
        restored.undoManager.redo()
        XCTAssertTrue(reopened.isDirty)
        let options = ImageAnnotationDrawing.Options(width: 280, height: 200,
            colorSpace: .displayP3, background: .transparent, dpi: 300)
        let output = root.appendingPathComponent("export.png")
        try await reopened.exportAnnotatedImage(request: reopened.fileContentRevision, options: options, to: output)
        let bytes = try Data(contentsOf: output)
        let rendered = try image(bytes)
        XCTAssertEqual(rendered.width, 280)
        XCTAssertEqual(rendered.height, 200)
        XCTAssertEqual(rendered.colorSpace?.copyICCData() as Data?,
                       CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data?)
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyDPIWidth] as? Double ?? 0, 300, accuracy: 0.1)
        let stroke = try pixel(rendered, x: (85 - 16) * 2, y: (60 - 10) * 2)
        XCTAssertGreaterThan(stroke.redComponent - stroke.greenComponent, 0.4)
        let transparent = try pixel(rendered, x: 270, y: 10)
        XCTAssertLessThan(transparent.alphaComponent, 0.01)
        XCTAssertEqual(try Data(contentsOf: sidecar), saved, "Export is not a save")
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertTrue(reopened.isDirty)
        do {
            try await reopened.exportAnnotatedImage(request: reopened.fileContentRevision, options: options, to: output)
            XCTFail("Export must not overwrite a prior target")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: output), bytes)
        let jpeg = root.appendingPathComponent("export.jpg")
        let jpegOptions = ImageAnnotationDrawing.Options(width: 140, height: 100,
            format: .jpeg, background: .white, dpi: 144)
        try await reopened.exportAnnotatedImage(request: reopened.fileContentRevision, options: jpegOptions, to: jpeg)
        let jpg = try image(Data(contentsOf: jpeg))
        XCTAssertEqual(jpg.width, 140)
        XCTAssertEqual(jpg.height, 100)
        XCTAssertGreaterThan(try pixel(jpg, x: 135, y: 5).redComponent, 0.9)
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testCopyAnnotatedDraftUsesActualCroppedPixelsWithoutWritingAndRejectsStaleRequests() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("copy.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        add(.rectangle, to: document, from: CGPoint(x: 15, y: 20), to: CGPoint(x: 50, y: 60))
        let farCorner = CGPoint(x: document.size.width, y: document.size.height)
        add(.crop, to: document, from: farCorner, to: CGPoint(x: 80, y: 80))
        let draft = document.state
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let request = file.fileContentRevision
        try await file.copyAnnotatedImage(request: request, to: pasteboard)
        let copied = try XCTUnwrap(pasteboard.data(forType: .png))
        let rendered = try image(copied)
        XCTAssertEqual(rendered.width, 80)
        XCTAssertEqual(rendered.height, 80)
        let color = try pixel(rendered, x: 15, y: 40)
        XCTAssertGreaterThan(color.redComponent - color.greenComponent, 0.4)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(document.state, draft)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ImageAnnotationSidecar.path(for: path.path)))
        do {
            try await file.copyAnnotatedImage(request: "retired request", to: pasteboard)
            XCTFail("An outdated request must not replace the clipboard")
        } catch WorkspaceError.changedExternally {}
        let cancelled = Task { try await file.copyAnnotatedImage(request: request, to: pasteboard) }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled copy must not publish") }
        catch is CancellationError {}
        XCTAssertEqual(pasteboard.data(forType: .png), copied)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(document.state, draft)
    }

    func testClippedPreviewAndExportPreserveStrokesExtendingBeyondShapeBounds() async throws {
        let source = try image(png())
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let poster = RasterDetail.Patch(image: source, rect: bounds)
        let crop = CGRect(x: 60, y: 20, width: 20, height: 40)
        let options = ImageAnnotationDrawing.Options(width: 20, height: 40)
        for kind in [ImageAnnotationLayer.Kind.rectangle, .ellipse] {
            let state = ImageAnnotationState(layers: [
                .init(kind: kind, start: CGPoint(x: 40, y: 25),
                      end: CGPoint(x: 59, y: 55), color: .red, strokeWidth: 8)
            ], crop: crop)
            let whole = try await ImageAnnotationDrawing.preview(
                state, poster: poster, detail: nil, region: bounds, scale: 1)
            let partial = try await ImageAnnotationDrawing.preview(
                state, poster: poster, detail: nil, region: crop, scale: 1)
            let exported = try await ImageAnnotationDrawing.export(state, source: .whole(source), options: options)
            let output = try image(exported)
            let expected = try pixel(whole.image, x: 60, y: 40)
            XCTAssertGreaterThan(expected.redComponent - expected.greenComponent, 0.5)
            for image in [partial.image, output] {
                let actual = try pixel(image, x: 0, y: 20)
                XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.02, "\(kind)")
                XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.02, "\(kind)")
                XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.02, "\(kind)")
                XCTAssertEqual(actual.alphaComponent, expected.alphaComponent, accuracy: 0.02, "\(kind)")
            }
        }
    }

    func testConcurrentFilteredExportsKeepTheirOwnPixelsAndColorSpace() async throws {
        let source = try image(png())
        let size = CGSize(width: source.width, height: source.height)
        let red = ImageAnnotationDocument(size: size)
        add(.blur, to: red, from: CGPoint(x: 4, y: 4), to: CGPoint(x: 76, y: 116))
        add(.rectangle, to: red, from: CGPoint(x: 12, y: 20), to: CGPoint(x: 60, y: 90))
        let blue = ImageAnnotationDocument(size: size)
        blue.color = .blue
        add(.pixelate, to: blue, from: CGPoint(x: 4, y: 4), to: CGPoint(x: 76, y: 116))
        add(.rectangle, to: blue, from: CGPoint(x: 12, y: 20), to: CGPoint(x: 60, y: 90))
        let first = red.state, second = blue.state
        let a = ImageAnnotationDrawing.Options(width: source.width, height: source.height, background: .white)
        let b = ImageAnnotationDrawing.Options(width: source.width, height: source.height, colorSpace: .displayP3, background: .black)
        for _ in 0..<12 {
            async let left = ImageAnnotationDrawing.export(first, source: .whole(source), options: a)
            async let right = ImageAnnotationDrawing.export(second, source: .whole(source), options: b)
            let (leftBytes, rightBytes) = try await (left, right)
            let leftImage = try image(leftBytes), rightImage = try image(rightBytes)
            let redStroke = try pixel(leftImage, x: 12, y: 50)
            let blueStroke = try pixel(rightImage, x: 12, y: 50)
            XCTAssertGreaterThan(redStroke.redComponent - redStroke.blueComponent, 0.4)
            XCTAssertGreaterThan(blueStroke.blueComponent - blueStroke.redComponent, 0.4)
            XCTAssertGreaterThan(try pixel(leftImage, x: 150, y: 50).redComponent, 0.95)
            XCTAssertLessThan(try pixel(rightImage, x: 150, y: 50).redComponent, 0.05)
            XCTAssertEqual(rightImage.colorSpace?.copyICCData() as Data?,
                           CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data?)
        }
    }

    func testFilteredCropAndRegionalPreviewMatchWholeCompositionAtBoundaries() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        let context = try XCTUnwrap(CGContext(data: nil, width: 240, height: 160,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(bounds)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 114, y: 0, width: 126, height: 160))
        let source = try XCTUnwrap(context.makeImage())
        let poster = RasterDetail.Patch(image: source, rect: bounds)
        let crop = CGRect(x: 114, y: 20, width: 80, height: 100)
        let regional = RasterDetail.region(.native(source), .identity, .up)
        let detail = try await regional.render(crop)
        let small = try XCTUnwrap(CGContext(data: nil, width: 12, height: 8,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        small.draw(source, in: CGRect(x: 0, y: 0, width: 12, height: 8))
        let reducedPoster = RasterDetail.Patch(image: try XCTUnwrap(small.makeImage()), rect: bounds)
        let rectangle = ImageAnnotationLayer(kind: .rectangle, start: CGPoint(x: 102, y: 40),
            end: CGPoint(x: 110, y: 110), color: .red, strokeWidth: 8)
        let blur = ImageAnnotationLayer(kind: .blur, start: .zero,
            end: CGPoint(x: 240, y: 160), color: .red, strokeWidth: 8)
        let pixelate = ImageAnnotationLayer(kind: .pixelate, start: CGPoint(x: 24, y: 8),
            end: CGPoint(x: 232, y: 152), color: .red, strokeWidth: 8)
        for (index, layers) in [[blur], [pixelate], [rectangle, blur, pixelate, blur]].enumerated() {
            let state = ImageAnnotationState(layers: layers.map { layer in
                // Each layer owns an independent identity, even if its geometry repeats.
                .init(kind: layer.kind, start: layer.start, end: layer.end,
                      color: layer.color, strokeWidth: layer.strokeWidth)
            }, crop: crop)
            for scale: CGFloat in [0.5, 1, 2] {
                let whole = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: nil, region: bounds, scale: scale)
                let partial = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: nil, region: crop, scale: scale)
                let width = Int(crop.width * scale), height = Int(crop.height * scale)
                let output = try image(await ImageAnnotationDrawing.export(state, source: .whole(source),
                    options: .init(width: width, height: height)))
                let expected = NSBitmapImageRep(cgImage: whole.image)
                let regionalOutput = try image(await ImageAnnotationDrawing.export(state, source: regional,
                    options: .init(width: width, height: height)))
                let exactPreview = try await ImageAnnotationDrawing.preview(
                    state, poster: reducedPoster, detail: detail, region: crop, scale: scale, original: regional)
                let images = [partial.image, output, regionalOutput, exactPreview.image].map(NSBitmapImageRep.init(cgImage:))
                if index == 0 && scale == 1 {
                    let boundary = try XCTUnwrap(expected.colorAt(x: 114, y: expected.pixelsHigh - 1 - 70)?.usingColorSpace(.sRGB))
                    XCTAssertLessThan(boundary.redComponent, 0.9, "The black pixels outside the crop must contribute")
                }
                if scale == 2 {
                    let letterboxed = try image(await ImageAnnotationDrawing.export(state, source: regional,
                        options: .init(width: width + 40, height: height, background: .transparent)))
                    XCTAssertEqual(try pixel(letterboxed, x: 5, y: height / 2).alphaComponent, 0, accuracy: 0.01)
                    let actual = try pixel(letterboxed, x: 20, y: height / 2)
                    let reference = try pixel(output, x: 0, y: height / 2)
                    XCTAssertEqual(actual.redComponent, reference.redComponent, accuracy: 0.025)
                    XCTAssertEqual(actual.greenComponent, reference.greenComponent, accuracy: 0.025)
                    XCTAssertEqual(actual.blueComponent, reference.blueComponent, accuracy: 0.025)
                }
                for x in [0, 1, width / 4, width / 2, width - 1] {
                    for y in [0, 1, height / 2, height - 2, height - 1] {
                        let reference = try XCTUnwrap(expected.colorAt(
                            x: x + Int(crop.minX * scale),
                            y: expected.pixelsHigh - 1 - y - Int(crop.minY * scale))?.usingColorSpace(.sRGB))
                        for bitmap in images {
                            let actual = try XCTUnwrap(bitmap.colorAt(x: x, y: height - 1 - y)?.usingColorSpace(.sRGB))
                            let description = "layers=\(index), scale=\(scale), x=\(x), y=\(y)"
                            XCTAssertEqual(actual.redComponent, reference.redComponent, accuracy: 0.025, description)
                            XCTAssertEqual(actual.greenComponent, reference.greenComponent, accuracy: 0.025, description)
                            XCTAssertEqual(actual.blueComponent, reference.blueComponent, accuracy: 0.025, description)
                            XCTAssertEqual(actual.alphaComponent, reference.alphaComponent, accuracy: 0.025, description)
                        }
                    }
                }
            }
        }
    }

    func testCoreImageExecutionFailureCannotPublishTransparentPixels() throws {
        let region = CGRect(x: 17, y: 9, width: 32, height: 24)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let failing = try FailingAnnotationRenderKernel.apply(withExtent: region, inputs: nil, arguments: nil)
        XCTAssertThrowsError(try ImageAnnotationDrawing.renderedImage(failing, area: region, space: space)) { error in
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertEqual(underlying?.domain, "Bailey.AnnotationRenderTest")
            XCTAssertEqual(underlying?.code, 42)
        }
        // The same renderer must still accept genuinely transparent imagery
        // and subsequent successful renders; opacity is not an error signal.
        let transparent = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
        let blank = try ImageAnnotationDrawing.renderedImage(transparent, area: region, space: space)
        XCTAssertEqual(try pixel(blank, x: 8, y: 8).alphaComponent, 0, accuracy: 0.001)
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1))
        let valid = try ImageAnnotationDrawing.renderedImage(red, area: region, space: space)
        XCTAssertEqual(valid.width, 32)
        XCTAssertEqual(valid.height, 24)
        let sample = try pixel(valid, x: 8, y: 8)
        XCTAssertEqual(sample.redComponent, 1, accuracy: 0.001)
        XCTAssertEqual(sample.alphaComponent, 1, accuracy: 0.001)
    }

    func testRegionalAnnotationSamplingMatchesWholeImageAcrossColorsAndZooms() async throws {
        // Fixed-seed coverage of filter chains, image/patch boundaries, alpha
        // and the fractional zooms at which implicit CG sampling diverged.
        var seed: UInt64 = 0x9284192
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 32) % UInt64(bound))
        }
        func channels(_ image: NSBitmapImageRep, x: Int, y: Int) throws -> [CGFloat] {
            let color = try XCTUnwrap(image.colorAt(x: x, y: image.pixelsHigh - 1 - y)?.usingColorSpace(.sRGB))
            return [color.redComponent * color.alphaComponent, color.greenComponent * color.alphaComponent,
                    color.blueComponent * color.alphaComponent, color.alphaComponent]
        }
        let bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        let scales: [CGFloat] = [0.25, 0.5, 0.75, 1, 1.5, 2, 3]
        let fractionalScales: [CGFloat] = [0.17, 0.37, 0.71, 1.37, 1.91, 2.11, 3.14159]
        let strokes: [CGFloat] = [1, 2.5, 7.25, 16, 64]
        let kinds: [ImageAnnotationLayer.Kind] = [.blur, .pixelate, .rectangle]
        for colorSpace in [ImageAnnotationDrawing.ColorSpace.sRGB, .displayP3] {
            let space = try XCTUnwrap(colorSpace.value)
            let context = try XCTUnwrap(CGContext(data: nil, width: 240, height: 160,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for y in stride(from: 0, to: 160, by: 4) {
                for x in stride(from: 0, to: 240, by: 4) {
                    let alpha = colorSpace == .sRGB ? 1 : CGFloat(next(5)) / 4
                    context.setFillColor(red: CGFloat(next(256)) / 255, green: CGFloat(next(256)) / 255,
                                         blue: CGFloat(next(256)) / 255, alpha: alpha)
                    context.fill(CGRect(x: x, y: y, width: 4, height: 4))
                }
            }
            let source = try XCTUnwrap(context.makeImage())
            let regional = RasterDetail.region(.native(source), .identity, .up)
            let poster = RasterDetail.Patch(image: source, rect: bounds)
            for index in 0..<100 {
                let scale = scales[index % scales.count]
                let x = next(45) * 4, y = next(25) * 4
                let crop = CGRect(x: x, y: y, width: (next((240 - x) / 4) + 1) * 4,
                                  height: (next((160 - y) / 4) + 1) * 4)
                let layers: [ImageAnnotationLayer] = (0..<(1 + next(4))).map { layer in
                    let lx = next(40) * 4, ly = next(25) * 4
                    let ex = lx + (next((240 - lx) / 4) + 1) * 4
                    let ey = ly + (next((160 - ly) / 4) + 1) * 4
                    let kind = layer == 0 ? (index.isMultiple(of: 2) ? .blur : .pixelate) : kinds[next(3)]
                    return .init(kind: kind, start: CGPoint(x: lx, y: ly), end: CGPoint(x: ex, y: ey),
                                 color: .red, strokeWidth: strokes[next(strokes.count)])
                }
                let state = ImageAnnotationState(layers: layers, crop: crop)
                let whole = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: nil, region: bounds, scale: scale)
                let partial = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: nil, region: crop, scale: scale)
                let width = Int(crop.width * scale), height = Int(crop.height * scale)
                let exported = try image(await ImageAnnotationDrawing.export(state, source: regional,
                    options: .init(width: width, height: height, colorSpace: colorSpace)))
                let reference = NSBitmapImageRep(cgImage: whole.image)
                let images = [partial.image, exported].map(NSBitmapImageRep.init(cgImage:))
                // A pan at a fractional zoom must sample exactly the same
                // global pixel grid, even when the requested rect is not
                // aligned to the device pixels and its rounded size changes.
                let fractional = fractionalScales[index % fractionalScales.count]
                let pan = CGRect(x: crop.minX + 1, y: crop.minY + 1,
                                 width: crop.width - 2, height: crop.height - 2)
                let fullFractional = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: nil, region: bounds, scale: fractional)
                let panned = try await ImageAnnotationDrawing.preview(
                    state, poster: poster, detail: nil, region: pan, scale: fractional)
                let panReference = NSBitmapImageRep(cgImage: fullFractional.image)
                let panBitmap = NSBitmapImageRep(cgImage: panned.image)
                let startX = Int((panned.rect.minX * fractional).rounded())
                let startY = Int((panned.rect.minY * fractional).rounded())
                for dx in Set([0, panned.image.width / 2, panned.image.width - 1]) {
                    for dy in Set([0, panned.image.height / 2, panned.image.height - 1]) {
                        let expected = try channels(panReference, x: startX + dx, y: startY + dy)
                        let actual = try channels(panBitmap, x: dx, y: dy)
                        for (a, e) in zip(actual, expected) {
                            XCTAssertEqual(a, e, accuracy: 0.025,
                                "\(colorSpace) pan \(index), zoom \(fractional), pixel (\(dx), \(dy))")
                        }
                    }
                }
                for dx in Set([0, min(1, width - 1), width / 4, width / 2, width - 1]) {
                    for dy in Set([0, min(1, height - 1), height / 4, height / 2, height - 1]) {
                        let expected = try channels(reference, x: Int(crop.minX * scale) + dx,
                                                    y: Int(crop.minY * scale) + dy)
                        for bitmap in images {
                            let actual = try channels(bitmap, x: dx, y: dy)
                            for (a, e) in zip(actual, expected) {
                                XCTAssertEqual(a, e, accuracy: 0.025,
                                    "\(colorSpace) case \(index), zoom \(scale), pixel (\(dx), \(dy))")
                            }
                        }
                    }
                }
            }
        }
    }

    func testSmartHighlighterUsesRecognizedImagePixelsAndKeepsAnUnmatchedDragFree() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 660, height: 240)
        let context = try XCTUnwrap(CGContext(data: nil, width: 660, height: 240, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Image editor",
            attributes: [.init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 55, nil)]))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: 40, y: 110)
        CTLineDraw(line, context)
        let image = try XCTUnwrap(context.makeImage())
        let regions = try await ImageAnnotationHighlightTargets.recognize(image, size: bounds.size)
        let text = try XCTUnwrap(regions.first(where: { $0.contains(CGPoint(x: 100, y: 135)) }),
                                 "Detected boxes: \(regions)")
        let drag = try XCTUnwrap(ImageAnnotationHighlightTargets.frame(
            from: CGPoint(x: 90, y: text.midY), to: CGPoint(x: 225, y: text.midY + 3), in: bounds, targets: regions))
        XCTAssertEqual(drag.minX, 90)
        XCTAssertEqual(drag.maxX, 225)
        XCTAssertEqual(drag.height, text.height + 4, accuracy: 2)
        XCTAssertTrue(bounds.contains(drag))
        XCTAssertNil(ImageAnnotationHighlightTargets.frame(
            from: CGPoint(x: 400, y: 50), to: CGPoint(x: 550, y: 88), in: bounds, targets: regions))
        XCTAssertNil(ImageAnnotationHighlightTargets.frame(
            from: CGPoint(x: 100, y: text.midY), to: CGPoint(x: 240, y: 20), in: bounds, targets: regions))
    }

    func testDeletingACounterRecountsTheRemainingMarkers() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 640, height: 360))
        for x: CGFloat in [100, 230, 360] {
            let point = CGPoint(x: x, y: 130)
            add(.number, to: document, from: point, to: point)
        }
        let original = document.state
        document.tool = .select
        document.select(at: CGPoint(x: 230, y: 130), tolerance: 0, extending: false)
        document.removeSelection()
        XCTAssertEqual(document.state.layers.map(\.id), [original.layers[0].id, original.layers[2].id])
        XCTAssertEqual(document.state.layers.map(\.text), ["1", "2"], "The last marker fills the removed position")
        document.undoManager.undo()
        XCTAssertEqual(document.state, original)
    }

    func testCounterSettingsOwnSequenceSizeAndAnchorIndependentlyOfDrawingWidth() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 800, height: 600))
        document.begin()
        document.tool = .number
        document.updateCounterSettings { $0 = .init(format: .upper, startingNumber: 25, size: .pt31) }
        XCTAssertFalse(document.isDirty)
        for x: CGFloat in [80, 190, 300, 410] {
            document.commitGesture(from: CGPoint(x: x - 12, y: 80), to: CGPoint(x: x, y: 120))
        }
        let current = document.state
        let settings = try XCTUnwrap(current.counterSettings)
        XCTAssertEqual((1...4).map(settings.label(for:)), ["Y", "Z", "AA", "AB"])
        XCTAssertEqual(current.layers.map(\.start), [80,190,300,410].map { CGPoint(x: $0, y: 120) })
        XCTAssertTrue(current.layers.allSatisfy { $0.start == $0.end })
        XCTAssertEqual(document.strokeWidth, 15)

        document.tool = .line
        document.setStrokeWidth(1)
        document.commitGesture(from: CGPoint(x: 80, y: 290), to: CGPoint(x: 190, y: 300))
        XCTAssertEqual(document.state.layers.last?.strokeWidth, 1)
        XCTAssertEqual(document.state.counterSettings, settings)
        document.tool = .select
        document.select(at: CGPoint(x: 325, y: 120), tolerance: 0, extending: false)
        XCTAssertEqual(document.selectedLayer?.id, current.layers[2].id, "Hit a stretched badge beyond its circle")
        XCTAssertNil(document.grip(at: CGPoint(x: 301, y: 120), tolerance: 5))
        XCTAssertTrue(document.canEditCounterSettings)
        let beforeResize = document.state
        document.setStrokeWidth(25)
        XCTAssertEqual(document.counterSettings.size, .pt45)
        XCTAssertEqual(document.state.layers, beforeResize.layers,
                       "Global size leaves layer identity and image anchors untouched")
        document.undoManager.undo()
        XCTAssertEqual(document.state, beforeResize)
        document.updateCounterSettings {
            $0.format = .roman
            $0.startingNumber = 4_000
        }
        XCTAssertEqual(document.counterSettings.label(for: 1), "MMMM")
        XCTAssertEqual(document.counterSettings.label(for: 4), "MMMMIII")
        document.duplicateSelection()
        XCTAssertEqual(document.state.layers.last?.text, "5")
        XCTAssertEqual(document.state.layers.last.map { document.counterSettings.label(for: Int($0.text)!) }, "MMMMIV")
        let saved = document.state
        XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: JSONEncoder().encode(saved))
            .validated(in: document.size), saved)
        document.updateCounterSettings { $0.startingNumber = 99_999; $0.format = .decimal }
        XCTAssertEqual(document.counterSettings.label(for: 1), "9999")
        XCTAssertEqual(document.counterSettings.label(for: 5), "10003")
        document.updateCounterSettings { $0.startingNumber = .min; $0.format = .roman }
        XCTAssertEqual(document.counterSettings.label(for: 1), "0")
        XCTAssertEqual(document.counterSettings.label(for: 5), "IV")
        XCTAssertEqual([26, 27, 52, 53, 702, 703].map(ImageAnnotationCounterFormat.lower.label),
                       ["z", "aa", "az", "ba", "zz", "aaa"])
        for keyPath in [\ImageAnnotationLayer.end, \.start] {
            var invalid = saved
            invalid.layers[0][keyPath: keyPath].x = -1
            XCTAssertThrowsError(try invalid.validated(in: document.size))
        }
        var invalid = saved
        invalid.layers[1].text = "3"
        XCTAssertThrowsError(try invalid.validated(in: document.size))
        invalid = saved
        invalid.counterSettings?.startingNumber = 10_000
        XCTAssertThrowsError(try invalid.validated(in: document.size))
    }

    func testAllCounterSizesClipAtTheAnchorAndMatchRegionAndExport() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 256, height: 144)
        let context = try XCTUnwrap(CGContext(data: nil, width: 256, height: 144, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let poster = RasterDetail.Patch(image: try XCTUnwrap(context.makeImage()), rect: bounds)
        let centers = [CGPoint(x: 25, y: 89), CGPoint(x: 130, y: 89), CGPoint(x: 5, y: 5)]
        let layers = centers.enumerated().map { index, center in
            ImageAnnotationLayer(kind: .number, start: center, end: center, color: .blue,
                                 strokeWidth: 2, text: String(index + 1))
        }
        for (size, diameter) in zip(ImageAnnotationCounterSize.allCases, [16, 20, 28, 34, 44, 64]) {
            let settings = ImageAnnotationCounterSettings(format: .upper, startingNumber: 26, size: size)
            let state = ImageAnnotationState(layers: layers, counterSettings: settings)
            let single = try XCTUnwrap(ImageAnnotationDrawing.counterPath(layers[0], settings: settings))
            let pill = try XCTUnwrap(ImageAnnotationDrawing.counterPath(layers[1], settings: settings))
            XCTAssertEqual(single.boundingBoxOfPath.width, CGFloat(diameter))
            XCTAssertEqual(single.boundingBoxOfPath.height, CGFloat(diameter))
            XCTAssertGreaterThan(pill.boundingBoxOfPath.width, CGFloat(diameter))
            XCTAssertEqual(pill.boundingBoxOfPath.height, CGFloat(diameter))
            let edge = try XCTUnwrap(ImageAnnotationDrawing.counterPath(layers[2], settings: settings))
            XCTAssertLessThan(edge.boundingBoxOfPath.minX, 0)
            XCTAssertEqual(edge.boundingBoxOfPath.midX, 5)
            let patch = try await ImageAnnotationDrawing.preview(state, poster: poster, detail: nil, region: bounds, scale: 1)
            let export = try await image(ImageAnnotationDrawing.export(state, source: .whole(poster.image),
                options: .init(width: 256, height: 144)))
            for rendered in [patch.image, export] {
                let point = try pixel(rendered, x: 130, y: 89 + diameter / 2 - 2)
                XCTAssertGreaterThan(point.blueComponent - point.redComponent, 0.8, "\(size)")
                let clipped = try pixel(rendered, x: 2, y: 5 + diameter / 2 - 2)
                XCTAssertGreaterThan(clipped.blueComponent - clipped.redComponent, 0.8, "\(size) at the edge")
                XCTAssertEqual(try pixel(rendered, x: 220, y: 90).redComponent, 1, accuracy: 0.01)
            }
        }
    }

    func testLegacyCounterKeepsItsLabelAndOvalUntilExplicitlyChangingSettings() async throws {
        let fixture = Data("""
        {"layers":[{"id":"00000000-0000-0000-0000-000000000033","kind":"number",
         "start":[52,40],"end":[116,68],"color":"blue","strokeWidth":8,"text":"9","via":[]}]}
        """.utf8)
        let bounds = CGRect(x: 0, y: 0, width: 180, height: 120)
        let old = try JSONDecoder().decode(ImageAnnotationState.self, from: fixture).validated(in: bounds.size)
        let document = ImageAnnotationDocument(size: bounds.size, state: old)
        document.begin()
        document.tool = .number
        XCTAssertEqual(document.state, old)
        XCTAssertFalse(document.isDirty)
        let context = try XCTUnwrap(CGContext(data: nil, width: 180, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let poster = RasterDetail.Patch(image: try XCTUnwrap(context.makeImage()), rect: bounds)
        let legacyLayer = try XCTUnwrap(old.layers.first)
        XCTAssertEqual(legacyLayer.text, "9")
        XCTAssertEqual(legacyLayer.bounds, CGRect(x: 52, y: 40, width: 64, height: 28))
        ImageAnnotationDrawing.drawVector(legacyLayer, bounds: bounds, in: context)
        let original = try XCTUnwrap(context.makeImage())
        let oldFlattened = try await ImageAnnotationDrawing.preview(old, poster: poster, detail: nil, region: bounds, scale: 1)
        for image in [original, oldFlattened.image] {
            XCTAssertEqual(try pixel(image, x: 54, y: 42).alphaComponent, 0, accuracy: 0.01)
            let interior = try pixel(image, x: 65, y: 54)
            XCTAssertEqual(interior.alphaComponent, 1, accuracy: 0.01)
            XCTAssertGreaterThan(interior.blueComponent - interior.redComponent, 0.95)
        }
        document.updateCounterSettings { $0.startingNumber = 8; $0.format = .roman }
        let edited = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(edited.id, old.layers[0].id)
        XCTAssertEqual(edited.start, CGPoint(x: 84, y: 54))
        XCTAssertEqual(edited.end, edited.start)
        XCTAssertEqual(document.counterSettings.label(for: 1), "VIII")
        document.undoManager.undo()
        XCTAssertEqual(document.state, old)
    }

    func testMaximumCounterLayersRenderWithOneSharedSequence() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let poster = RasterDetail.Patch(image: try XCTUnwrap(context.makeImage()), rect: bounds)
        let settings = ImageAnnotationCounterSettings(format: .decimal, startingNumber: 9_999, size: .pt11)
        let layers = (0..<ImageAnnotationState.maximumLayers).map { index in
            let point = CGPoint(x: (index % 32) * 19 + 10, y: (index / 32) * 11 + 7)
            return ImageAnnotationLayer(kind: .number, start: point, end: point, color: .blue,
                                        strokeWidth: 2, text: String(index + 1))
        }
        let state = try ImageAnnotationState(layers: layers, counterSettings: settings).validated(in: bounds.size)
        XCTAssertEqual(settings.label(for: layers.count), "11022")
        let clock = ContinuousClock()
        for count in [32, 128, state.layers.count] {
            var sampleState = state
            sampleState.layers = Array(state.layers.prefix(count))
            var samples: [Duration] = []
            for _ in 0..<10 {
                let start = clock.now
                let patch = try await ImageAnnotationDrawing.preview(sampleState, poster: poster, detail: nil, region: bounds, scale: 1)
                samples.append(start.duration(to: clock.now))
                if count == state.layers.count {
                    let badge = try pixel(patch.image, x: 618, y: 348)
                    XCTAssertGreaterThan(badge.blueComponent - badge.redComponent, 0.7)
                }
                XCTAssertEqual(try pixel(patch.image, x: 638, y: 358).redComponent, 1, accuracy: 0.01)
            }
            samples.sort()
            print("Counter regional render count=\(count) median \(samples[5]), max \(samples[9])")
        }
    }

    func testSpotlightRetainsExposedRegionsAndDimsOnlyTheImage() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 120)
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let source = try XCTUnwrap(context.makeImage())
        let document = ImageAnnotationDocument(size: bounds.size)
        document.begin()
        document.color = .blue
        add(.filledRectangle, to: document, from: CGPoint(x: 162, y: 10), to: CGPoint(x: 192, y: 26))
        add(.spotlight, to: document, from: CGPoint(x: 30, y: 38), to: CGPoint(x: 100, y: 95))
        add(.spotlight, to: document, from: CGPoint(x: 72, y: 46), to: CGPoint(x: 149, y: 100))
        XCTAssertEqual(document.state.layers.map(\.kind), [.filledRectangle, .spotlight, .spotlight])
        let exported = try await image(ImageAnnotationDrawing.export(document.state, source: .whole(source),
            options: .init(width: 200, height: 120)))
        for x in [40, 85, 130] {
            XCTAssertEqual(try pixel(exported, x: x, y: 65).redComponent, 1, accuracy: 0.01,
                           "Disjoint holes and their overlap all expose the original once")
        }
        XCTAssertEqual(try pixel(exported, x: 10, y: 65).redComponent, 0.55, accuracy: 0.01)
        let mark = try pixel(exported, x: 180, y: 20)
        XCTAssertEqual(mark.blueComponent, 1, accuracy: 0.01, "A prior mark stays above the dim image")
    }

    func testSpotlightResizeAndOpacityUseTheExistingUndoStack() throws {
        let document = ImageAnnotationDocument(size: CGSize(width: 240, height: 180))
        document.begin()
        document.tool = .spotlight
        XCTAssertFalse(document.canEditSpotlightOpacity)
        document.setSpotlightShape(.roundedRectangle)
        document.commitGesture(from: CGPoint(x: 99, y: 82), to: CGPoint(x: 20, y: 26))
        document.setSpotlightShape(.ellipse)
        document.commitGesture(from: CGPoint(x: 130, y: 28), to: CGPoint(x: 203, y: 102))
        let state = document.state
        XCTAssertTrue(document.canEditSpotlightOpacity)
        XCTAssertEqual(state.spotlightOpacity, 0.45)
        XCTAssertEqual(state.layers.map(\.spotlightShape), [.roundedRectangle, .ellipse])
        let first = try XCTUnwrap(state.layers.first)
        XCTAssertFalse(first.hit(CGPoint(x: 20, y: 26), tolerance: 0))
        XCTAssertTrue(first.hit(CGPoint(x: 60, y: 51), tolerance: 0))
        XCTAssertFalse(state.layers[1].hit(CGPoint(x: 132, y: 30), tolerance: 0))
        document.select(at: CGPoint(x: 60, y: 51), tolerance: 0, extending: false)
        XCTAssertEqual(document.canvasSelection, [first.id])
        XCTAssertEqual(document.spotlightShape, .roundedRectangle)
        XCTAssertNil(document.grip(at: CGPoint(x: 20, y: 54), tolerance: 3))
        let corner = try XCTUnwrap(document.grip(at: CGPoint(x: 20, y: 26), tolerance: 3))
        document.commitGrip(corner, to: CGPoint(x: 12, y: 19), constrained: false)
        XCTAssertEqual(document.selectedLayer?.bounds, CGRect(x: 12, y: 19, width: 87, height: 63))
        document.undoManager.undo()
        XCTAssertEqual(document.state, state)
        document.commitGesture(from: CGPoint(x: 60, y: 51), to: CGPoint(x: 72, y: 60))
        XCTAssertEqual(document.state.layers.count, 2)
        XCTAssertEqual(document.selectedLayer?.bounds, first.bounds.offsetBy(dx: 12, dy: 9))
        document.setSpotlightShape(.ellipse)
        XCTAssertEqual(document.selectedLayer?.id, first.id)
        XCTAssertEqual(document.selectedLayer?.spotlightShape, .ellipse)
        document.duplicateSelection()
        XCTAssertEqual(document.state.layers.count, 3)
        XCTAssertNotEqual(document.selectedLayer?.id, first.id)
        XCTAssertEqual(document.selectedLayer?.spotlightShape, .ellipse)

        let beforeSlider = document.state
        document.editSpotlightOpacity(true)
        document.setSpotlightOpacity(0.66)
        document.setSpotlightOpacity(0.79)
        XCTAssertEqual(document.state, beforeSlider, "An ongoing adjustment is not saved")
        XCTAssertEqual(document.canvasState.spotlightOpacity, 0.79)
        document.editSpotlightOpacity(false)
        let changed = document.state
        XCTAssertEqual(changed.spotlightOpacity, 0.79)
        XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: JSONEncoder().encode(changed))
            .validated(in: document.size), changed)
        document.undoManager.undo()
        XCTAssertEqual(document.state, beforeSlider, "A complete slider drag is one Undo")
        document.undoManager.redo()
        XCTAssertEqual(document.state, changed)
        document.editSpotlightOpacity(true)
        document.setSpotlightOpacity(0.05)
        document.tool = .select
        document.editSpotlightOpacity(false)
        XCTAssertEqual(document.canvasState, changed)
        XCTAssertFalse(document.canEditSpotlightOpacity)

        for value: CGFloat in [0, 1, .nan, .infinity] {
            var invalid = changed
            invalid.spotlightOpacity = value
            XCTAssertThrowsError(try invalid.validated(in: document.size))
        }
        var invalid = changed
        invalid.layers[0].kind = .rectangle
        XCTAssertThrowsError(try invalid.validated(in: document.size))
    }

    func testSpotlightLegacyOrderAndNewCroppedPreviewMatchTheirExports() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 120)
        let fixture = Data("""
        {"layers":[
        {"id":"00000000-0000-0000-0000-000000000001","kind":"filledRectangle","start":[162,10],
        "end":[192,26],"color":"blue","strokeWidth":2,"text":"","via":[]},
        {"id":"00000000-0000-0000-0000-000000000002","kind":"spotlight","start":[30,38],
        "end":[100,95],"color":"black","strokeWidth":2,"text":"","via":[]}]}
        """.utf8)
        let old = try JSONDecoder().decode(ImageAnnotationState.self, from: fixture).validated(in: bounds.size)
        XCTAssertNil(old.spotlightOpacity)
        XCTAssertNil(old.layers.last?.spotlightShape)
        let document = ImageAnnotationDocument(size: bounds.size, state: old)
        document.begin()
        document.tool = .spotlight
        document.editSpotlightOpacity(true)
        document.editSpotlightOpacity(false)
        XCTAssertEqual(document.state, old, "Opening or clicking the dimness control must not migrate a legacy file")
        XCTAssertFalse(document.isDirty)

        for space: ImageAnnotationDrawing.ColorSpace in [.sRGB, .displayP3] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: space == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 12, width: 200, height: 108))
            let base = try XCTUnwrap(context.makeImage())
            let legacy = try await image(ImageAnnotationDrawing.export(old, source: .whole(base),
                options: .init(width: 200, height: 120, colorSpace: space)))
            XCTAssertEqual(try pixel(legacy, x: 179, y: 20).blueComponent, 0.52, accuracy: 0.02,
                           "A sidecar without new fields retains its original z-order and dimness")
            let crop = CGRect(x: 20, y: 4, width: 156, height: 104)
            let shapes: [(ImageAnnotationSpotlightShape, CGPoint, CGPoint)] = [
                (.rectangle, CGPoint(x: 9, y: 23), CGPoint(x: 78, y: 80)),
                (.roundedRectangle, CGPoint(x: 52, y: 13), CGPoint(x: 124, y: 94)),
                (.ellipse, CGPoint(x: 92, y: 37), CGPoint(x: 184, y: 110))
            ]
            let state = ImageAnnotationState(layers: shapes.map { shape, start, end in
                ImageAnnotationLayer(kind: .spotlight, start: start, end: end, color: .black, strokeWidth: 2,
                                     spotlightShape: shape)
            }, crop: crop, spotlightOpacity: 0.65)
            for scale: CGFloat in [0.5, 1, 2] {
                let patch = try await ImageAnnotationDrawing.preview(state, poster: .init(image: base, rect: bounds),
                    detail: nil, region: crop, scale: scale)
                let output = try await image(ImageAnnotationDrawing.export(state, source: .whole(base),
                    options: .init(width: Int(crop.width * scale), height: Int(crop.height * scale), colorSpace: space)))
                XCTAssertEqual(patch.rect, crop)
                for (x, y, expectedRed, expectedAlpha): (CGFloat, CGFloat, CGFloat, CGFloat) in [
                    (30, 50, 1, 1), (63, 51, 1, 1), (111, 69, 1, 1), (166, 73, 1, 1),
                    (48, 94, 0.35, 1), (164, 40, 0.35, 1), (30, 6, 0, 0.65)
                ] {
                    let px = Int((x - crop.minX) * scale), py = Int((y - crop.minY) * scale)
                    for image in [patch.image, output] {
                        let color = try pixel(image, x: px, y: py)
                        XCTAssertEqual(color.redComponent, expectedRed, accuracy: 0.02,
                                       "\(space) at \(scale)×, \(x), \(y)")
                        XCTAssertEqual(color.alphaComponent, expectedAlpha, accuracy: 0.02)
                    }
                }
            }
        }
    }

    func testMaximumSpotlightLayerRegionPreservesVisiblePixels() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let poster = RasterDetail.Patch(image: try XCTUnwrap(context.makeImage()), rect: bounds)
        let shapes = ImageAnnotationSpotlightShape.allCases
        let state = ImageAnnotationState(layers: (0..<ImageAnnotationState.maximumLayers).map { index in
            let x = CGFloat((index % 32) * 19 + 5), y = CGFloat((index / 32) * 10 + 5)
            return ImageAnnotationLayer(kind: .spotlight, start: CGPoint(x: x, y: y),
                end: CGPoint(x: x + 23, y: y + 14), color: .black, strokeWidth: 2,
                spotlightShape: shapes[index % shapes.count])
        }, spotlightOpacity: 0.65)
        _ = try state.validated(in: bounds.size)
        let clock = ContinuousClock()
        var samples: [Duration] = []
        for _ in 0..<10 {
            let start = clock.now
            let patch = try await ImageAnnotationDrawing.preview(state, poster: poster, detail: nil, region: bounds, scale: 1)
            samples.append(start.duration(to: clock.now))
            XCTAssertEqual(try pixel(patch.image, x: 26, y: 12).redComponent, 1, accuracy: 0.01)
            XCTAssertEqual(try pixel(patch.image, x: 638, y: 358).redComponent, 0.35, accuracy: 0.01)
        }
        samples.sort()
        print("Spotlight maximum-layer regional render median \(samples[5]), max \(samples[9])")
    }

    func testAdditionalMarksRenderDistinctPixelsAndKeepSolidRedactionLast() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 120)
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let source = try XCTUnwrap(context.makeImage())
        let options = ImageAnnotationDrawing.Options(width: 200, height: 120)
        let original = try await ImageAnnotationDrawing.export(.init(), source: .whole(source), options: options)
        var outputs: Set<Data> = []
        let tools: [ImageAnnotationTool] = [
            .line, .filledRectangle, .highlight, .spotlight, .blackout, .arrow
        ]
        for tool in tools {
            let document = ImageAnnotationDocument(size: bounds.size)
            add(tool, to: document, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 140, y: 90))
            XCTAssertEqual(document.state.layers.first?.kind.rawValue, tool.rawValue)
            let bytes = try await ImageAnnotationDrawing.export(document.state, source: .whole(source), options: options)
            XCTAssertNotEqual(bytes, original, tool.rawValue)
            XCTAssertTrue(outputs.insert(bytes).inserted, tool.rawValue)
            let exported = try image(bytes)
            let center = try pixel(exported, x: 60, y: 60)
            switch tool {
            case .highlight:
                XCTAssertGreaterThan(center.redComponent, 0.85)
                XCTAssertLessThan(center.blueComponent, 0.85)
            case .spotlight:
                XCTAssertGreaterThan(center.redComponent, 0.95)
                XCTAssertLessThan(try pixel(exported, x: 5, y: 5).redComponent, 0.8)
            case .blackout:
                XCTAssertLessThan(center.redComponent, 0.02)
                XCTAssertEqual(center.alphaComponent, 1, accuracy: 0.01)
                add(.filledRectangle, to: document, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 70, y: 70))
                document.color = .blue
                let patch = try await ImageAnnotationDrawing.preview(document.state,
                    poster: .init(image: source, rect: bounds), detail: nil, region: bounds, scale: 1)
                XCTAssertLessThan(try pixel(patch.image, x: 60, y: 60).blueComponent, 0.02)
            default: break
            }
        }
        let document = ImageAnnotationDocument(size: bounds.size)
        document.begin()
        document.tool = .ellipse
        let square = document.proposedGesture(from: CGPoint(x: 30, y: 30), to: CGPoint(x: 120, y: 60),
                                               constrained: true).layers.first
        XCTAssertEqual(square?.bounds.size, CGSize(width: 30, height: 30))
        var textOutputs: Set<Data> = []
        for style in ImageAnnotationTextStyle.choices {
            let text = ImageAnnotationDocument(size: bounds.size)
            text.begin()
            text.tool = .text
            text.setTextStyle(style)
            text.commitGesture(from: CGPoint(x: 20, y: 85), to: CGPoint(x: 20, y: 85))
            text.textEdit?.text = "Text Style"
            text.commitText()
            let layer = try XCTUnwrap(text.state.layers.first)
            XCTAssertEqual(layer.textStyle ?? .plain, style)
            XCTAssertTrue(text.canvasSelection.isEmpty, "The text tool cannot drag selection handles")
            text.tool = .select
            XCTAssertEqual(text.canvasSelection, [layer.id])
            let encoded = try JSONEncoder().encode(text.state)
            XCTAssertEqual(try JSONDecoder().decode(ImageAnnotationState.self, from: encoded), text.state)
            let bytes = try await ImageAnnotationDrawing.export(text.state, source: .whole(source), options: options)
            XCTAssertTrue(textOutputs.insert(bytes).inserted, style.rawValue)
            let sample = XCTAttachment(data: bytes, uniformTypeIdentifier: UTType.png.identifier)
            sample.name = "Text style pixels: " + style.rawValue
            sample.lifetime = .keepAlways
            add(sample)
        }
    }

    func testFiltersChangeActualPixelsAndRespectLayerOrder() async throws {
        let source = try image(png())
        let region = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let doc = ImageAnnotationDocument(size: region.size)
        add(.blur, to: doc, from: CGPoint(x: 4, y: 4), to: CGPoint(x: 76, y: 116))
        add(.rectangle, to: doc, from: CGPoint(x: 12, y: 20), to: CGPoint(x: 60, y: 90))
        let options = ImageAnnotationDrawing.Options(width: source.width, height: source.height)
        let result = try image(await ImageAnnotationDrawing.export(doc.state, source: .whole(source), options: options))
        let blurred = try pixel(result, x: 34, y: 34)
        XCTAssertGreaterThan(blurred.redComponent, 0.05)
        XCTAssertLessThan(blurred.redComponent, 0.95)
        let stroke = try pixel(result, x: 12, y: 50)
        XCTAssertGreaterThan(stroke.redComponent - stroke.greenComponent, 0.4)
        let preview = try await ImageAnnotationDrawing.preview(doc.state,
            poster: .init(image: source, rect: region), detail: nil, region: region, scale: 1)
        let visible = try pixel(preview.image, x: 12, y: 50)
        XCTAssertEqual(visible.redComponent, stroke.redComponent, accuracy: 0.04)
        XCTAssertEqual(visible.greenComponent, stroke.greenComponent, accuracy: 0.04)
        let reverse = ImageAnnotationState(layers: Array(doc.state.layers.reversed()))
        let reversed = try image(await ImageAnnotationDrawing.export(reverse, source: .whole(source), options: options))
        let filteredStroke = try pixel(reversed, x: 12, y: 50)
        XCTAssertLessThan(filteredStroke.redComponent - filteredStroke.greenComponent, stroke.redComponent - stroke.greenComponent)
    }

    func testSidecarConflictsFirstCreationAndReplacedSourcePreserveBothDrafts() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("same.png")
        let original = try png()
        try original.write(to: path)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let first = try await open(path)
        let second = try await open(path)
        defer { first.retireContent(); second.retireContent() }
        let a = try XCTUnwrap(first.imageAnnotations), b = try XCTUnwrap(second.imageAnnotations)
        add(.rectangle, to: a, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 90, y: 90))
        add(.ellipse, to: b, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 100, y: 100))
        async let saveA: Void = first.save()
        async let saveB: Void = second.save()
        _ = await (saveA, saveB)
        XCTAssertNotEqual(first.isDirty, second.isDirty)
        let winner = first.isDirty ? b : a
        let loser = first.isDirty ? first : second
        XCTAssertNotNil(loser.saveError)
        let stored = try Data(contentsOf: sidecar)
        XCTAssertEqual(try ImageAnnotationSidecar.decode(stored, version: WorkspaceFileVersion(data: original),
                                                         size: winner.size), winner.state)
        let x = try await open(path), y = try await open(path)
        defer { x.retireContent(); y.retireContent() }
        let xd = try XCTUnwrap(x.imageAnnotations), yd = try XCTUnwrap(y.imageAnnotations)
        add(.arrow, to: xd, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 50, y: 50))
        add(.number, to: yd, from: CGPoint(x: 45, y: 45), to: CGPoint(x: 45, y: 45))
        await x.save()
        XCTAssertFalse(x.isDirty)
        let updated = try Data(contentsOf: sidecar)
        await y.save()
        XCTAssertTrue(y.isDirty)
        XCTAssertNotNil(y.saveError)
        XCTAssertEqual(try Data(contentsOf: sidecar), updated)
        let other = try png(offset: 1)
        try other.write(to: path, options: .atomic)
        add(.arrow, to: xd, from: CGPoint(x: 10, y: 20), to: CGPoint(x: 70, y: 80))
        await x.save()
        XCTAssertTrue(x.isDirty)
        XCTAssertNotNil(x.saveError)
        XCTAssertEqual(try Data(contentsOf: path), other)
        XCTAssertEqual(try Data(contentsOf: sidecar), updated)
        let replaced = try await open(path)
        defer { replaced.retireContent() }
        XCTAssertNil(replaced.imageAnnotations)
        XCTAssertNotNil(replaced.annotationError)
        XCTAssertFalse(replaced.canAnnotateImage)
    }

    func testReviewedSidecarConflictRequiresSameOriginalAndReviewedLayers() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("same.png")
        let original = try png()
        try original.write(to: path)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let first = try await open(path)
        let second = try await open(path)
        defer { first.retireContent(); second.retireContent() }
        let a = try XCTUnwrap(first.imageAnnotations), b = try XCTUnwrap(second.imageAnnotations)
        add(.rectangle, to: a, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 90, y: 90))
        add(.ellipse, to: b, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 100, y: 100))
        await first.save()
        await second.save()
        XCTAssertTrue(second.canCompareSaveConflict)
        let disk = try Data(contentsOf: sidecar)
        let review = try await second.compareSaveConflict()
        XCTAssertEqual(review.diskVersion, WorkspaceFileVersion(data: disk))
        XCTAssertTrue(review.review.rows.contains { $0.kind == .added })
        XCTAssertTrue(review.review.rows.contains { $0.kind == .removed })
        XCTAssertEqual(try Data(contentsOf: sidecar), disk)
        add(.arrow, to: a, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 50, y: 50))
        await first.save()
        let newer = try Data(contentsOf: sidecar)
        do {
            try await second.resolveSaveConflict(review)
            XCTFail("Reviewed layers are stale")
        } catch WorkspaceError.changedExternally {}
        XCTAssertEqual(try Data(contentsOf: sidecar), newer)
        let next = try await second.compareSaveConflict()
        let replacement = try png(offset: 1)
        try replacement.write(to: path, options: .atomic)
        do {
            try await second.resolveSaveConflict(next)
            XCTFail("An annotation approval cannot apply to a different image")
        } catch WorkspaceError.changedExternally {}
        XCTAssertEqual(try Data(contentsOf: path), replacement)
        XCTAssertEqual(try Data(contentsOf: sidecar), newer)
        XCTAssertTrue(second.isDirty)
        try original.write(to: path, options: .atomic)
        let last = try await second.compareSaveConflict()
        try await second.resolveSaveConflict(last)
        XCTAssertFalse(second.isDirty)
        XCTAssertNil(second.saveError)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try ImageAnnotationSidecar.decode(Data(contentsOf: sidecar),
                                                         version: WorkspaceFileVersion(data: original),
                                                         size: b.size), b.state)
    }

    func testLateIndependentSidecarPublicationRetainsDisplacedLayersAndDraft() async throws {
        for replacing in [false, true] {
            let root = try makeRoot()
            let path = root.appendingPathComponent("image 中文.png")
            let original = try png()
            try original.write(to: path)
            let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
            let rival = root.appendingPathComponent("rival.json")
            let seed = try await open(path)
            defer { seed.retireContent() }
            let initial = try XCTUnwrap(seed.imageAnnotations)
            add(.arrow, to: initial, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 35, y: 35))
            await seed.save()
            XCTAssertFalse(seed.isDirty)
            let baseline = try Data(contentsOf: sidecar)
            let other = ImageAnnotationDocument(size: initial.size, state: initial.state)
            add(.ellipse, to: other, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 50, y: 50))
            let version = WorkspaceFileVersion(data: original)
            let external = try await ImageAnnotationSidecar.encode(other.state, version: version, size: other.size)
            try external.write(to: rival)
            let backend = LocalWorkspaceBackend(beforeConditionalPublication: {
                try publishIndependentFile(rival, to: $0, replacing: replacing)
            })
            let file = try await open(path, backend: backend)
            defer { file.retireContent() }
            let doc = try XCTUnwrap(file.imageAnnotations)
            add(.rectangle, to: doc, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 60, y: 60))
            let draft = doc.state
            await file.save()
            XCTAssertFalse(FileManager.default.fileExists(atPath: rival.path), "Independent publication must have run")
            XCTAssertTrue(file.isDirty)
            XCTAssertEqual(doc.state, draft)
            XCTAssertNotNil(file.saveError)
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let recovery = entries.filter { $0.lastPathComponent.hasPrefix("Bailey Save Recovery ") }
            XCTAssertEqual(recovery.count, 1)
            guard let directory = recovery.first else { continue }
            let stored = directory.appendingPathComponent(sidecar.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertTrue(file.saveError?.contains(stored.path) == true,
                          "Expected recovery at \(stored.path), got \(file.saveError ?? "nil")")
            let written = try Data(contentsOf: sidecar)
            XCTAssertEqual(try ImageAnnotationSidecar.decode(written, version: version, size: doc.size), draft)
            XCTAssertEqual(try Data(contentsOf: path), original)
            await file.save()
            XCTAssertTrue(file.isDirty)
            XCTAssertTrue(file.saveError?.contains(stored.path) == true, "A retry must retain the exact recovery location")
            XCTAssertEqual(try Data(contentsOf: sidecar), written)
            XCTAssertEqual(try Data(contentsOf: stored), external)
            try baseline.write(to: sidecar, options: .atomic)
            await file.save()
            XCTAssertFalse(file.isDirty)
            XCTAssertNil(file.saveError)
            XCTAssertEqual(try Data(contentsOf: sidecar), written)
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertEqual(try Data(contentsOf: path), original)
        }
    }

    func testExistingSidecarHasOnlyOneSuccessfulConcurrentPublisher() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("concurrent.png")
        let original = try png()
        try original.write(to: path)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let seed = try await open(path)
        defer { seed.retireContent() }
        let doc = try XCTUnwrap(seed.imageAnnotations)
        add(.arrow, to: doc, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 35, y: 35))
        await seed.save()
        XCTAssertFalse(seed.isDirty)
        for attempt in 0..<12 {
            let a = try await open(path), b = try await open(path)
            let da = try XCTUnwrap(a.imageAnnotations), db = try XCTUnwrap(b.imageAnnotations)
            add(.rectangle, to: da, from: CGPoint(x: 10 + attempt, y: 15), to: CGPoint(x: 40, y: 50))
            add(.ellipse, to: db, from: CGPoint(x: 25, y: 25 + attempt), to: CGPoint(x: 70, y: 75))
            async let left: Void = a.save()
            async let right: Void = b.save()
            _ = await (left, right)
            XCTAssertNotEqual(a.isDirty, b.isDirty)
            let winner = a.isDirty ? db : da
            let loser = a.isDirty ? a : b
            XCTAssertNotNil(loser.saveError)
            XCTAssertEqual(try ImageAnnotationSidecar.decode(Data(contentsOf: sidecar),
                version: WorkspaceFileVersion(data: original), size: winner.size), winner.state)
            XCTAssertEqual(try Data(contentsOf: path), original)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                           [path.lastPathComponent, sidecar.lastPathComponent])
            a.retireContent()
            b.retireContent()
        }
    }

    func testAuthorizedWindowsReviewedSidecarRejectsStaleLayersAndReplacedOriginal() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Requires the authorized isolated Windows SSH host")
        }
        let id = UUID().uuidString.prefix(8)
        let socket = "/tmp/bailey-image-review-a-\(id).sock"
        let rivalSocket = "/tmp/bailey-image-review-b-\(id).sock"
        let backend = SSHWorkspaceBackend(runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 25)
        let rival = SSHWorkspaceBackend(runner: SSHHostCommandRunner(host: host, socket: rivalSocket), timeout: 25)
        try await withPublicationSSHFixture(host: host, backend: rival, sockets: [socket, rivalSocket],
                                            prefix: "bailey-review-image") { root in
            let path = root + "/标注.png"
            let sidecar = ImageAnnotationSidecar.path(for: path)
            let original = try png()
            let replacement = try png(offset: 1)
            let version = WorkspaceFileVersion(data: original)
            try await rival.write(path: path, data: original)
            let remoteStat = try await backend.stat(path: path)
            XCTAssertEqual(remoteStat?.size, original.count)
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(atPath: root) }
            let sentinel = Data("Mac-only sidecar".utf8)
            try replacement.write(to: URL(fileURLWithPath: path))
            try sentinel.write(to: URL(fileURLWithPath: sidecar))
            let first = FileTab(path: path, backend: rival, workspaceIdentity: "ssh:\(host)")
            let second = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:\(host)")
            defer { first.retireContent(); second.retireContent() }
            first.loadIfNeeded()
            second.loadIfNeeded()
            // Loading spans several separately bounded SSH commands. Wait for
            // their actual terminal state rather than a local-image deadline.
            try await waitFor("Both remote image documents finished loading", timeout: .seconds(125)) {
                if case .loading = first.content { return false }
                if case .loading = second.content { return false }
                return true
            }
            let a = try XCTUnwrap(first.imageAnnotations, first.annotationError ?? "First remote image unavailable")
            let b = try XCTUnwrap(second.imageAnnotations, second.annotationError ?? "Second remote image unavailable")
            add(.arrow, to: a, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 60, y: 60))
            add(.ellipse, to: b, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 100, y: 100))
            XCTAssertTrue(first.isDirty, "First draft must actually contain an annotation")
            XCTAssertTrue(second.isDirty, "Second draft must actually contain an annotation")
            XCTAssertNil(a.sidecarVersion)
            XCTAssertNil(b.sidecarVersion)
            let aBytes = try await ImageAnnotationSidecar.encode(a.state, version: version, size: a.size)
            let bBytes = try await ImageAnnotationSidecar.encode(b.state, version: version, size: b.size)
            await first.save()
            XCTAssertFalse(first.isDirty)
            XCTAssertNil(first.saveError)
            let initial = try await rival.read(path: sidecar, maxBytes: aBytes.count)
            XCTAssertEqual(initial, aBytes)
            await second.save()
            XCTAssertTrue(second.isDirty)
            XCTAssertTrue(second.canCompareSaveConflict)
            let firstReview = try await second.compareSaveConflict()
            XCTAssertEqual(firstReview.diskVersion, WorkspaceFileVersion(data: aBytes))
            XCTAssertEqual(firstReview.draftVersion, WorkspaceFileVersion(data: bBytes))
            XCTAssertTrue(firstReview.review.rows.contains { $0.kind == .added })
            XCTAssertTrue(firstReview.review.rows.contains { $0.kind == .removed })
            let unchanged = try await rival.read(path: sidecar, maxBytes: aBytes.count)
            XCTAssertEqual(unchanged, aBytes)
            print("REVIEW_IMAGE_LIVE first creation conflict and read-only comparison verified")
            add(.rectangle, to: a, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 40, y: 40))
            await first.save()
            XCTAssertFalse(first.isDirty)
            let newer = try await rival.read(path: sidecar, maxBytes: ImageAnnotationSidecar.maximumBytes)
            do {
                try await second.resolveSaveConflict(firstReview)
                XCTFail("Stale layer approval must be refused")
            } catch WorkspaceError.changedExternally {}
            let retained = try await rival.read(path: sidecar, maxBytes: newer.count)
            XCTAssertEqual(retained, newer)
            print("REVIEW_IMAGE_LIVE stale layer confirmation rejected")
            let secondReview = try await second.compareSaveConflict()
            try await rival.write(path: path, data: replacement)
            do {
                try await second.resolveSaveConflict(secondReview)
                XCTFail("The reviewed sidecar cannot overwrite after the original changes")
            } catch WorkspaceError.changedExternally {}
            let protected = try await rival.read(path: sidecar, maxBytes: newer.count)
            XCTAssertEqual(protected, newer)
            XCTAssertTrue(second.isDirty)
            print("REVIEW_IMAGE_LIVE replaced original rejected")
            try await rival.write(path: path, data: original)
            let fresh = try await second.compareSaveConflict()
            try await second.resolveSaveConflict(fresh)
            XCTAssertFalse(second.isDirty)
            XCTAssertNil(second.saveError)
            let saved = try await rival.read(path: sidecar, maxBytes: bBytes.count)
            XCTAssertEqual(saved, bBytes)
            let source = try await rival.read(path: path, maxBytes: original.count)
            XCTAssertEqual(source, original)
            let reopened = FileTab(path: path, backend: rival, workspaceIdentity: "ssh:\(host)")
            defer { reopened.retireContent() }
            reopened.loadIfNeeded()
            try await waitFor("Remote sidecar finished reopening", timeout: .seconds(125)) {
                if case .loading = reopened.content { return false }
                return true
            }
            XCTAssertEqual(reopened.imageAnnotations?.state, b.state)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), replacement)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sidecar)), sentinel)
            let remaining = try await rival.list(directory: root)
            XCTAssertEqual(Set(remaining.map(\.name)), ["标注.png", "标注.png" + ImageAnnotationSidecar.suffix])
        }
    }

    func testAuthorizedWindowsSidecarPersistsOnlyOnRemoteMachineAndRejectsCompetingWrites() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Requires the authorized isolated Windows SSH host")
        }
        let socket = "/tmp/bailey-annotation-" + UUID().uuidString.prefix(8) + ".sock"
        let runner = PublicationAcknowledgementRunner(host: host, socket: socket)
        let backend = SSHWorkspaceBackend(runner: runner, timeout: 25)
        try await withPublicationSSHFixture(host: host, backend: backend, sockets: [socket],
                                            prefix: "bailey-annotation") { root in
            let name = "图像.png"
            let path = root + "/" + name
            let target = ImageAnnotationSidecar.path(for: path)
            let original = try png()
            let version = WorkspaceFileVersion(data: original)
            let size = CGSize(width: 160, height: 120)
            try await backend.write(path: path, data: original)
            // A same-path Mac fixture is intentionally different; neither
            // remote source reads nor sidecar publication may consult it.
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(atPath: root) }
            let local = try png(offset: 1)
            try local.write(to: URL(fileURLWithPath: path))
            let sentinel = Data("Local sentinel".utf8)
            try sentinel.write(to: URL(fileURLWithPath: target))

            let first = ImageAnnotationDocument(size: size)
            let second = ImageAnnotationDocument(size: size)
            add(.arrow, to: first, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 60, y: 60))
            add(.ellipse, to: second, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 100, y: 100))
            let a = try await ImageAnnotationSidecar.encode(first.state, version: version, size: size)
            let b = try await ImageAnnotationSidecar.encode(second.state, version: version, size: size)
            func compete(_ data: Data, previous: WorkspaceFileVersion?) async -> Bool {
                do {
                    try await ImageAnnotationSidecar.publish(data, image: path, backend: backend,
                        version: version, previous: previous)
                    return true
                } catch { return false }
            }
            async let createA = compete(a, previous: nil)
            async let createB = compete(b, previous: nil)
            let createdPair = await (createA, createB)
            XCTAssertNotEqual(createdPair.0, createdPair.1)
            let saved = try await backend.read(path: target, maxBytes: ImageAnnotationSidecar.maximumBytes)
            XCTAssertEqual(saved, createdPair.0 ? a : b)
            let previous = WorkspaceFileVersion(data: saved)
            // Different content from the shared baseline is essential to the
            // actual check-and-publish race, even when one wins immediately.
            add(.number, to: first, from: CGPoint(x: 25, y: 25), to: CGPoint(x: 25, y: 25))
            add(.rectangle, to: second, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 30, y: 30))
            let c = try await ImageAnnotationSidecar.encode(first.state, version: version, size: size)
            let d = try await ImageAnnotationSidecar.encode(second.state, version: version, size: size)
            async let replaceA = compete(c, previous: previous)
            async let replaceB = compete(d, previous: previous)
            let replacedPair = await (replaceA, replaceB)
            XCTAssertNotEqual(replacedPair.0, replacedPair.1)
            let result = try await backend.read(path: target, maxBytes: ImageAnnotationSidecar.maximumBytes)
            XCTAssertEqual(result, replacedPair.0 ? c : d)
            let restored = await ImageAnnotationSidecar.load(image: path, backend: backend, version: version, size: size)
            guard case .existing(let state, _) = restored else { throw WorkspaceError.notFound }
            XCTAssertEqual(state, replacedPair.0 ? first.state : second.state)
            // A lost reply is not a rejected publication. Prove both the
            // initial create and a later update against the real remote bytes.
            let recoveryName = "acknowledgement.png"
            let recoveryPath = root + "/" + recoveryName
            let recoveryTarget = ImageAnnotationSidecar.path(for: recoveryPath)
            try await backend.write(path: recoveryPath, data: original)
            await runner.loseNextAcknowledgement()
            try await ImageAnnotationSidecar.publish(a, image: recoveryPath, backend: backend,
                                                    version: version, previous: nil)
            let createdBytes = try await backend.read(path: recoveryTarget, maxBytes: a.count)
            XCTAssertEqual(createdBytes, a)
            do {
                try await ImageAnnotationSidecar.publish(a, image: recoveryPath, backend: backend,
                                                        version: version, previous: nil)
                XCTFail("A definite already-exists response must remain a rejection, even for identical bytes")
            } catch let error as CocoaError where error.code == .fileWriteFileExists {}
            await runner.loseNextAcknowledgement()
            try await ImageAnnotationSidecar.publish(b, image: recoveryPath, backend: backend,
                                                    version: version, previous: WorkspaceFileVersion(data: a))
            let updatedBytes = try await backend.read(path: recoveryTarget, maxBytes: b.count)
            XCTAssertEqual(updatedBytes, b)
            do {
                try await ImageAnnotationSidecar.publish(b, image: recoveryPath, backend: backend,
                                                        version: version, previous: WorkspaceFileVersion(data: a))
                XCTFail("A definite changed-version response must remain a rejection")
            } catch WorkspaceError.changedExternally {}
            let recoverySource = try await backend.read(path: recoveryPath, maxBytes: original.count)
            XCTAssertEqual(recoverySource, original)
            let remaining = try await backend.list(directory: root)
            XCTAssertEqual(Set(remaining.map(\.name)), [name, name + ImageAnnotationSidecar.suffix,
                recoveryName, recoveryName + ImageAnnotationSidecar.suffix])
            let remoteSource = try await backend.read(path: path, maxBytes: original.count)
            XCTAssertEqual(remoteSource, original)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), local)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), sentinel)
            // Exercise the real remote Files operations, not a mock backend.
            let destination = root + "/paired-copy"
            try await backend.createDirectory(path: destination)
            let tree = FileTreeModel()
            await tree.sync(root: root, backend: backend, scope: "ssh:" + host)
            let copy = await tree.performFileOperation(.copy, paths: [path, target], into: destination)
            XCTAssertTrue(copy.failures.isEmpty, copy.failures.joined(separator: "\n"))
            let copiedImage = destination + "/" + name
            let copiedSidecar = ImageAnnotationSidecar.path(for: copiedImage)
            XCTAssertEqual(Set(copy.succeeded.compactMap(\.destination)), [copiedImage, copiedSidecar])
            let copiedBytes = try await backend.read(path: copiedImage, maxBytes: original.count)
            let copiedAnnotation = try await backend.read(path: copiedSidecar, maxBytes: result.count)
            XCTAssertEqual(copiedBytes, original)
            XCTAssertEqual(copiedAnnotation, result)
            let item = try XCTUnwrap(tree.items.first { $0.path == path })
            let newName = "重命名.png"
            let renamed = await tree.rename(item, to: newName)
            let newPath = root + "/" + newName
            XCTAssertEqual(renamed, newPath)
            let moved = await tree.performFileOperation(.move, paths: [newPath], into: destination)
            XCTAssertTrue(moved.failures.isEmpty, moved.failures.joined(separator: "\n"))
            let newDestination = destination + "/" + newName
            let newAnnotation = ImageAnnotationSidecar.path(for: newDestination)
            let movedImage = try await backend.read(path: newDestination, maxBytes: original.count)
            let movedAnnotation = try await backend.read(path: newAnnotation, maxBytes: result.count)
            XCTAssertEqual(movedImage, original)
            XCTAssertEqual(movedAnnotation, result)
            let deleted = await tree.performFileOperation(.delete, paths: [newDestination, newAnnotation], into: nil)
            XCTAssertTrue(deleted.failures.isEmpty, deleted.failures.joined(separator: "\n"))
            let after = try await backend.list(directory: destination)
            XCTAssertEqual(Set(after.map(\.name)), [name, name + ImageAnnotationSidecar.suffix])
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), local)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), sentinel)
        }
    }

    func testInvalidSidecarsAndDanglingLinksCannotBecomeWritableDocuments() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("image.png")
        let original = try png()
        try original.write(to: path)
        let version = WorkspaceFileVersion(data: original)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let badLayer = ImageAnnotationLayer(kind: .arrow, start: CGPoint(x: -1, y: 0),
            end: CGPoint(x: 1, y: 1), color: .red, strokeWidth: 2)
        let oversized = Array(repeating: badLayer, count: ImageAnnotationState.maximumLayers + 1)
        let legacy = """
            {"schema":1,"sourceSHA256":"\(version.sha256)","sourceBytes":\(version.byteCount),
             "pixelSize":[160,120],"annotations":{"layers":[
              {"id":"B3226ED0-4111-4D04-9491-183ABBD129D8","kind":"rectangle","start":[10,10],
               "end":[20,20],"color":"blue","strokeWidth":2,"text":""}]}}
            """
        let invalid = [
            Data(legacy.utf8),
            Data(legacy.replacingOccurrences(of: #""text":""}"#, with: #""text":"","via":null}"#).utf8),
            Data(),
            Data("not JSON".utf8),
            try JSONEncoder().encode(ImageAnnotationSidecar.Record(schema: 99, sourceSHA256: version.sha256,
                sourceBytes: version.byteCount, pixelSize: CGSize(width: 160, height: 120), annotations: .init())),
            try JSONEncoder().encode(ImageAnnotationSidecar.Record(schema: 1, sourceSHA256: version.sha256,
                sourceBytes: version.byteCount, pixelSize: CGSize(width: 160, height: 120),
                annotations: .init(layers: [badLayer]))),
            try JSONEncoder().encode(ImageAnnotationSidecar.Record(schema: 1, sourceSHA256: version.sha256,
                sourceBytes: version.byteCount, pixelSize: CGSize(width: 160, height: 120),
                annotations: .init(layers: oversized))),
        ]
        for data in invalid {
            try data.write(to: sidecar)
            let file = try await open(path)
            XCTAssertNil(file.imageAnnotations)
            XCTAssertNotNil(file.annotationError)
            await file.save()
            XCTAssertEqual(try Data(contentsOf: sidecar), data)
            file.retireContent()
        }
        try FileManager.default.removeItem(at: sidecar)
        let missing = root.appendingPathComponent("missing.json")
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: missing)
        let file = try await open(path)
        defer { file.retireContent() }
        XCTAssertNil(file.imageAnnotations)
        XCTAssertNotNil(file.annotationError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testLocalTransferCarriesValidatedPairWithoutOverwritingOrMovingSidecarAlone() async throws {
        let root = try makeRoot()
        let folder = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("target")
        for url in [folder, destination] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let path = folder.appendingPathComponent("image.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        add(.arrow, to: document, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 50, y: 50))
        await file.save()
        XCTAssertFalse(file.isDirty)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let annotations = try Data(contentsOf: sidecar)
        let output = destination.appendingPathComponent(path.lastPathComponent)
        let outputSidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: output.path))
        let backend = LocalWorkspaceBackend.shared
        for move in [false, true] {
            do {
                _ = try await backend.transferLocalFile(from: sidecar.path, into: destination.path, move: move)
                XCTFail("Selecting only the sidecar must not separate it from its image")
            } catch {}
        }
        try Data("unrelated".utf8).write(to: outputSidecar)
        do {
            _ = try await backend.transferLocalFile(from: path.path, into: destination.path, move: true)
            XCTFail("A destination sidecar collision must stop the entire move")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: outputSidecar), Data("unrelated".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), annotations)
        try FileManager.default.removeItem(at: outputSidecar)
        _ = try await backend.transferLocalFile(from: path.path, into: destination.path, move: false)
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertEqual(try Data(contentsOf: outputSidecar), annotations)
        XCTAssertEqual(try Data(contentsOf: sidecar), annotations)
        let copied = try await open(output)
        XCTAssertEqual(copied.imageAnnotations?.state, document.state)
        copied.retireContent()
        try FileManager.default.removeItem(at: output)
        try FileManager.default.removeItem(at: outputSidecar)
        _ = try await backend.transferLocalFile(from: path.path, into: destination.path, move: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertEqual(try Data(contentsOf: outputSidecar), annotations)
        let restored = try await open(output)
        defer { restored.retireContent() }
        XCTAssertEqual(restored.imageAnnotations?.state, document.state)
    }

    func testChineseEmojiAnnotationReopensEditsAndRendersRealGlyphs() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("text.png")
        let original = try png(width: 600, height: 400)
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        let point = CGPoint(x: 350, y: 300)
        add(.text, to: document, from: point, to: point)
        document.textEdit?.text = "标注🙂"
        document.commitText()
        let first = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(first.text, "标注🙂")
        await file.save()
        XCTAssertFalse(file.isDirty)
        let other = try await open(path)
        defer { other.retireContent() }
        let reopened = try XCTUnwrap(other.imageAnnotations)
        XCTAssertEqual(reopened.state.layers, [first])
        let options = ImageAnnotationDrawing.Options(width: 600, height: 400)
        let before = try await other.annotatedImageData(request: other.fileContentRevision, options: options)
        let bitmap = NSBitmapImageRep(cgImage: try image(before))
        let rect = first.bounds.integral
        var paintedPixels = 0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: 399 - y))
                if color.alphaComponent > 0.25 { paintedPixels += 1 }
            }
        }
        XCTAssertGreaterThan(paintedPixels, 30, "The transparent right half must contain rendered text pixels")
        reopened.begin()
        reopened.editSelectedText(at: CGPoint(x: rect.midX, y: rect.midY))
        XCTAssertEqual(reopened.textEdit?.id, first.id)
        reopened.textEdit?.text = "修改🙂：第二行\n新文本"
        reopened.commitText()
        let edited = try XCTUnwrap(reopened.state.layers.first)
        XCTAssertEqual(edited.id, first.id)
        XCTAssertEqual(edited.text, "修改🙂：第二行\n新文本")
        let after = try await other.annotatedImageData(request: other.fileContentRevision, options: options)
        XCTAssertNotEqual(after, before)
        reopened.undoManager.undo()
        XCTAssertEqual(reopened.state.layers, [first])
        XCTAssertFalse(other.isDirty)
        reopened.undoManager.redo()
        XCTAssertTrue(other.isDirty)
        await other.save()
        XCTAssertFalse(other.isDirty)
        let persisted = try Data(contentsOf: URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path)))
        XCTAssertEqual(try ImageAnnotationSidecar.decode(persisted, version: WorkspaceFileVersion(data: original),
                                                        size: reopened.size).layers, [edited])
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testSpaceExhaustionPreservesDraftsAndExistingExportsAndAllowsRetry() async throws {
        guard let path = ProcessInfo.processInfo.environment["BAILEY_WRITE_FAILURE_ROOT"] else {
            throw XCTSkip("Set BAILEY_WRITE_FAILURE_ROOT to a disposable, bounded test volume")
        }
        let volume = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let capacity = try XCTUnwrap(volume.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity)
        XCTAssertLessThanOrEqual(capacity, 512 * 1_048_576)
        guard capacity <= 512 * 1_048_576,
              try volume.resourceValues(forKeys: [.volumeURLKey]).volume?.resolvingSymlinksInPath().path == volume.resolvingSymlinksInPath().path
        else { return XCTFail("Use a dedicated small mounted test volume, not a folder on the system disk") }
        let root = try makeRoot(on: volume)
        let source = root.appending(path: "source.png")
        let original = try png()
        try original.write(to: source)
        let annotation = try await open(source)
        defer { annotation.retireContent() }
        let document = try XCTUnwrap(annotation.imageAnnotations)
        XCTAssertTrue(annotation.canAnnotateImage)
        add(.rectangle, to: document, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 30, y: 30))
        XCTAssertTrue(annotation.isDirty)
        await annotation.save()
        XCTAssertNil(annotation.saveError)
        XCTAssertFalse(annotation.isDirty)
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: source.path))
        let savedSidecar = try Data(contentsOf: sidecar)
        add(.arrow, to: document, from: CGPoint(x: 35, y: 30), to: CGPoint(x: 85, y: 90))
        let draft = document.state
        let replacement = root.appending(path: "existing.png")
        let previous = try png(offset: 1)
        try previous.write(to: replacement)
        let options = ImageAnnotationDrawing.Options(width: 160, height: 120)
        let target = try await annotation.prepareAnnotationExport(request: annotation.fileContentRevision,
                                                                  options: options, to: replacement)
        let newImage = root.appending(path: "new.png")
        let newSVG = root.appending(path: "vector.png")
        let svg = root.appending(path: "drawing.svg")
        let oldSVG = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\" height=\"32\"><rect width=\"32\" height=\"32\" fill=\"red\"/></svg>"
        try Data(oldSVG.utf8).write(to: svg)
        let vector = FileTab(path: svg.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { vector.retireContent() }
        try await vector.waitForText()
        vector.autoSaveSuspendedForClose = true
        vector.replaceFixtureText(oldSVG.replacingOccurrences(of: "red", with: "blue"))
        await vector.showSVGPreview(request: vector.textPreviewRequestID)
        let csv = root.appending(path: "table.csv")
        let html = root.appending(path: "page.html")
        let txt = root.appending(path: "plain.txt")
        let markdown = root.appending(path: "document.md")
        let textInputs = [(csv, "Name,Value\r\nA,old\r\n"), (html, "<h1>old</h1>\n"),
                          (txt, "old\n"), (markdown, "# old\r\n\r\n**old**\n")]
        var tabs: [(FileTab, URL, Data, String)] = []
        defer { for (file, _, _, _) in tabs { file.retireContent() } }
        for (url, originalText) in textInputs {
            let bytes = Data(originalText.utf8)
            try bytes.write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            let text = originalText.replacingOccurrences(of: "old", with: "new 中文")
            file.replaceFixtureText(text)
            tabs.append((file, url, bytes, text))
        }

        func outOfSpace(_ error: Error) -> Bool {
            let e = error as NSError
            if e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC) { return true }
            if e.domain == NSCocoaErrorDomain && e.code == CocoaError.Code.fileWriteOutOfSpace.rawValue { return true }
            if let underlying = e.userInfo[NSUnderlyingErrorKey] as? Error { return outOfSpace(underlying) }
            return false
        }
        let filler = root.appending(path: "space-reservation")
        XCTAssertTrue(FileManager.default.createFile(atPath: filler.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: filler) }
        let handle = try FileHandle(forWritingTo: filler)
        defer { try? handle.close() }
        // Only the disposable volume can be exhausted; cap writes by its actual size.
        func fill(_ count: Int, limit: Int) throws {
            let bytes = Data(repeating: 0xA7, count: count)
            for _ in 0..<limit {
                do { try handle.write(contentsOf: bytes) }
                catch {
                    guard outOfSpace(error) else { throw error }
                    return
                }
            }
            XCTFail("The bounded test volume did not report ENOSPC")
        }
        try fill(1_048_576, limit: capacity / 1_048_576 + 1)
        try fill(4096, limit: 512)
        try? handle.synchronize()
        try handle.close()

        let namesBefore = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        do {
            try await LocalWorkspaceBackend.shared.writeNewFile(path: newSVG.path, data: Data(repeating: 0xA8, count: 1_048_576))
            XCTFail("The real publication must fail with exhausted space")
        } catch { XCTAssertTrue(outOfSpace(error), "\(error)") }
        for (file, url, bytes, text) in tabs {
            await file.save()
            XCTAssertNotNil(file.saveError, url.lastPathComponent)
            XCTAssertTrue(file.isDirty)
            XCTAssertEqual(file.text, text)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        await vector.save()
        await annotation.save()
        XCTAssertTrue(vector.isDirty)
        XCTAssertNotNil(vector.saveError)
        XCTAssertTrue(annotation.isDirty)
        XCTAssertNotNil(annotation.saveError)
        for (url, confirmed) in [(newImage, false), (replacement, true)] {
            do {
                try await annotation.exportAnnotatedImage(request: annotation.fileContentRevision, options: options,
                    to: url, confirmedTarget: confirmed ? target : nil)
                XCTFail("Export must not publish on the exhausted volume")
            } catch { XCTAssertTrue(outOfSpace(error), "\(error)") }
        }
        do {
            try await vector.exportSVGPNG(request: vector.textPreviewRequestID, options: .init(width: 32, height: 32), to: newSVG)
            XCTFail("SVG export must fail without leaving a target")
        } catch { XCTAssertTrue(outOfSpace(error), "\(error)") }
        XCTAssertEqual(try Data(contentsOf: svg), Data(oldSVG.utf8))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), savedSidecar)
        XCTAssertEqual(try Data(contentsOf: replacement), previous)
        XCTAssertEqual(document.state, draft)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), namesBefore)
        try FileManager.default.removeItem(at: filler)
        for (file, url, _, text) in tabs {
            await file.save()
            XCTAssertNil(file.saveError)
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: url), Data(text.utf8))
        }
        await annotation.save()
        await vector.save()
        XCTAssertFalse(annotation.isDirty)
        XCTAssertFalse(vector.isDirty)
        XCTAssertNil(annotation.saveError)
        XCTAssertNil(vector.saveError)
        XCTAssertEqual(try Data(contentsOf: svg), Data(vector.text.utf8))
        XCTAssertEqual(try ImageAnnotationSidecar.decode(Data(contentsOf: sidecar),
            version: WorkspaceFileVersion(data: original), size: document.size), draft)
        try await annotation.exportAnnotatedImage(request: annotation.fileContentRevision, options: options, to: newImage)
        try await vector.exportSVGPNG(request: vector.textPreviewRequestID, options: .init(width: 32, height: 32), to: newSVG)
        XCTAssertEqual(try image(Data(contentsOf: newImage)).width, 160)
        XCTAssertEqual(try image(Data(contentsOf: newSVG)).width, 32)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: replacement), previous)
        let retryTarget = try await annotation.prepareAnnotationExport(request: annotation.fileContentRevision,
                                                                      options: options, to: replacement)
        try await annotation.exportAnnotatedImage(request: annotation.fileContentRevision, options: options,
                                                   to: replacement, confirmedTarget: retryTarget)
        XCTAssertEqual(try Data(contentsOf: replacement), try Data(contentsOf: newImage))
        print("WRITE_SPACE: real ENOSPC, four text formats, annotation sidecar, new/replacement exports, cleanup and retry passed")
    }

    func testReadOnlyDirectoryAndCancelledExportPreserveDraftAndLeaveNoTargets() async throws {
        let root = try makeRoot()
        let directory = root.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let path = directory.appendingPathComponent("image.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        add(.blur, to: document, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 60, y: 60))
        let draft = document.state
        let options = ImageAnnotationDrawing.Options(width: 160, height: 120)
        let target = directory.appendingPathComponent("export.png")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        XCTAssertFalse(FileManager.default.isWritableFile(atPath: directory.path))
        await file.save()
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        do {
            try await file.exportAnnotatedImage(request: file.fileContentRevision, options: options, to: target)
            XCTFail("Read-only directory must not permit a new export")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["image.png"])
        XCTAssertEqual(document.state, draft)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let cancelled = Task {
            try await file.exportAnnotatedImage(request: file.fileContentRevision, options: options, to: target)
        }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled export must not publish") }
        catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["image.png"])
        XCTAssertEqual(document.state, draft)
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let stored = try Data(contentsOf: URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path)))
        try await file.exportAnnotatedImage(request: file.fileContentRevision, options: options, to: target)
        XCTAssertEqual(try image(Data(contentsOf: target)).width, 160)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))), stored)
    }

    func testAllEXIFOrientationsSurviveAnnotationSaveAndPixelExport() async throws {
        let root = try makeRoot()
        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 80,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for (index, color) in [NSColor.white, .green, .blue, .yellow].enumerated() {
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: (index % 2) * 60, y: (1 - index / 2) * 40, width: 60, height: 40))
        }
        let source = try XCTUnwrap(context.makeImage())
        for orientation in 1...8 {
            let data = NSMutableData()
            let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, source, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            let original = data as Data
            let path = root.appendingPathComponent("orientation-\(orientation).jpg")
            try original.write(to: path)
            let file = try await open(path)
            defer { file.retireContent() }
            guard case .image(let preview) = file.content else { return XCTFail("Expected original raster") }
            let document = try XCTUnwrap(file.imageAnnotations)
            let width = orientation >= 5 ? 80 : 120
            let height = orientation >= 5 ? 120 : 80
            XCTAssertEqual(document.size, CGSize(width: width, height: height))
            add(.rectangle, to: document, from: CGPoint(x: 8, y: 8), to: CGPoint(x: 34, y: 34))
            let expected = document.state
            await file.save()
            XCTAssertFalse(file.isDirty)
            let restored = try await open(path)
            defer { restored.retireContent() }
            XCTAssertEqual(restored.imageAnnotations?.state, expected)
            let options = ImageAnnotationDrawing.Options(width: width, height: height)
            let output = root.appendingPathComponent("export-\(orientation).png")
            try await restored.exportAnnotatedImage(request: restored.fileContentRevision, options: options, to: output)
            let rendered = try image(Data(contentsOf: output))
            XCTAssertEqual(rendered.width, width)
            XCTAssertEqual(rendered.height, height)
            let stroke = try pixel(rendered, x: 8, y: 20)
            XCTAssertGreaterThan(stroke.redComponent - stroke.greenComponent, 0.4, "EXIF \(orientation) stroke")
            for (x, y) in [(width - 15, 15), (15, height - 15), (width - 15, height - 15)] {
                let actual = try pixel(rendered, x: x, y: y)
                let expected = try pixel(preview.poster, x: x, y: y)
                XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.06, "EXIF \(orientation)")
                XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.06)
                XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.06)
            }
            XCTAssertEqual(try Data(contentsOf: path), original)
        }
    }

    private func mountedClipboardTestVolume() throws -> URL {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let marker = project.appendingPathComponent(".build/.file-clipboard-test-volume")
        guard let mount = try? String(contentsOf: marker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              (mount.hasPrefix("/private/tmp/bailey-clipboard-vol.") ||
                  mount.hasPrefix("/tmp/bailey-clipboard-vol.")),
              mount.hasSuffix("/mounted") else {
            throw XCTSkip("Requires an isolated mounted test volume; never a user volume")
        }
        return URL(fileURLWithPath: mount)
    }

    func testActualFilesTreeRenamesAndDeletesValidatedImagePair() async throws {
        let root = try makeRoot(on: mountedClipboardTestVolume())
        let folder = root.appendingPathComponent("paired")
        let target = root.appendingPathComponent("target")
        for directory in [folder, target] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let path = folder.appendingPathComponent("image.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        add(.arrow, to: document, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 50, y: 50))
        await file.save()
        XCTAssertFalse(file.isDirty)
        let sidecar = ImageAnnotationSidecar.path(for: path.path)
        let stored = try Data(contentsOf: URL(fileURLWithPath: sidecar))
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let row = try XCTUnwrap(tree.items.first { $0.path == folder.path })
        await tree.toggle(row)
        for half in [sidecar] {
            let item = try XCTUnwrap(tree.items.first { $0.path == half })
            let rename = await tree.rename(item, to: "renamed-" + item.name)
            XCTAssertNil(rename)
            for operation in [FileTreeModel.FileOperation.copy, .move, .delete] {
                let result = await tree.performFileOperation(operation, paths: [half],
                    into: operation == .delete ? nil : target.path)
                XCTAssertTrue(result.succeeded.isEmpty)
                XCTAssertEqual(result.failures.count, 1)
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sidecar)), stored)
        let item = try XCTUnwrap(tree.items.first { $0.path == path.path })
        let renamed = await tree.rename(item, to: "renamed.png")
        let moved = folder.appendingPathComponent("renamed.png")
        XCTAssertEqual(renamed, moved.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar))
        let restored = try await open(moved)
        XCTAssertEqual(restored.imageAnnotations?.state, document.state)
        restored.retireContent()
        XCTAssertEqual(try Data(contentsOf: moved), original)
        let movedSidecar = ImageAnnotationSidecar.path(for: moved.path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: movedSidecar)), stored)
        let localCopy = try makeRoot()
        XCTAssertNotEqual(LocalFileIdentity.read(root.path)?.device, LocalFileIdentity.read(localCopy.path)?.device)
        let transferred = await LocalWorkspaceBackend.shared.transferLocalFiles([moved], into: localCopy.path, move: true)
        XCTAssertTrue(transferred.failures.isEmpty, transferred.failures.joined(separator: "\n"))
        XCTAssertEqual(transferred.moved.count, 2)
        let copiedImage = localCopy.appendingPathComponent(moved.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: copiedImage), original)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: ImageAnnotationSidecar.path(for: copiedImage.path))), stored)
        // Restore another pair to the disposable volume for the real tree deletion.
        let copied = await LocalWorkspaceBackend.shared.transferLocalFiles([copiedImage], into: folder.path)
        XCTAssertEqual(copied.copied.count, 2, copied.failures.joined(separator: "\n"))
        // The pair was recreated by an independent file operation. Refresh the
        // actual tree before issuing a command against its current rows.
        let refreshed = await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertTrue(refreshed)
        XCTAssertTrue(tree.items.contains { $0.path == moved.path })
        let revealed = await tree.revealFile(moved.path)
        XCTAssertTrue(revealed)
        let traversal = await tree.performFileOperation(.delete,
            paths: [folder.path + "/../paired/" + moved.lastPathComponent], into: nil)
        XCTAssertTrue(traversal.succeeded.isEmpty)
        XCTAssertEqual(traversal.failures.count, 1)
        XCTAssertEqual(try Data(contentsOf: moved), original)
        let deleted = await tree.performFileOperation(.delete, paths: [moved.path, movedSidecar], into: nil)
        XCTAssertTrue(deleted.failures.isEmpty, deleted.failures.joined(separator: "\n"))
        XCTAssertEqual(Set(deleted.succeeded.map(\.source)), [moved.path, movedSidecar])
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: movedSidecar))
    }

    func testNativeCloseVetoPreservesConflictedAnnotationDraft() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("close.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        let document = try XCTUnwrap(file.imageAnnotations)
        add(.rectangle, to: document, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 40, y: 40))
        await file.save()
        let other = try await open(path)
        defer { other.retireContent() }
        let otherDocument = try XCTUnwrap(other.imageAnnotations)
        add(.arrow, to: otherDocument, from: CGPoint(x: 60, y: 10), to: CGPoint(x: 100, y: 40))
        await other.save()
        XCTAssertFalse(other.isDirty)
        add(.ellipse, to: document, from: CGPoint(x: 10, y: 60), to: CGPoint(x: 40, y: 90))
        let draft = document.state
        let sidecar = URL(fileURLWithPath: ImageAnnotationSidecar.path(for: path.path))
        let accepted = try Data(contentsOf: sidecar)
        let project = Project(customDirectory: "/fixture/annotation close", layout: .init())
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 720, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        project.onPresentationWindow = { window }
        defer { window.close(); file.retireContent() }
        project.close(tab)
        try await waitFor("Native annotation close sheet") { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitFor("Conflicted save vetoes the close") { !file.autoSaveSuspendedForClose && file.saveError != nil }
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(document.state, draft)
        XCTAssertEqual(try Data(contentsOf: sidecar), accepted)
        project.close(tab)
        try await waitFor("Native discard confirmation") { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertSecondButtonReturn)
        try await waitFor("Explicit discard closes annotation tab") { project.tabs.isEmpty }
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), accepted)
    }

    func testAnnotationKeysFollowOnlyTheNativeCanvasAndCommitTheDrawnPath() async throws {
        let original = try png(width: 400, height: 300)
        let path = try makeRoot().appendingPathComponent("keys.png")
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        func findCanvas(in view: NSView) -> PreviewScrollView? {
            if let scroll = view as? PreviewScrollView { return scroll }
            return view.subviews.lazy.compactMap(findCanvas).first
        }
        try await waitFor("Mount the standalone file viewer") {
            host.layoutSubtreeIfNeeded()
            return findCanvas(in: host)?.documentView?.bounds.size == document.size
        }
        let scroll = try XCTUnwrap(findCanvas(in: host))
        let canvas = try XCTUnwrap(scroll.documentView)
        func key(_ letter: String, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 0))
            window.sendEvent(event)
        }
        func mouse(_ type: NSEvent.EventType, _ x: Int, _ y: Int) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: canvas.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        XCTAssertTrue(window.makeFirstResponder(scroll))
        try key("r")
        XCTAssertEqual(document.tool, .select, "Preview has no tool shortcuts")
        let annotate = try XCTUnwrap(scroll.accessibilityCustomActions()?.first {
            $0.name == String(localized: "Annotate Image", table: "Editor")
        })
        XCTAssertTrue(try XCTUnwrap(annotate.handler)())
        XCTAssertTrue(window.firstResponder === scroll)
        let tools: [(String, ImageAnnotationTool)] = [
            ("p", .pen), ("r", .rectangle), ("v", .select), ("a", .arrow), ("e", .ellipse),
            ("t", .text), ("n", .number), ("b", .blur), ("m", .pixelate), ("c", .crop)
        ]
        for (letter, tool) in tools {
            try key(letter)
            XCTAssertEqual(document.tool, tool)
        }
        for flags: NSEvent.ModifierFlags in [.shift, .control, .option] {
            try key("r", modifiers: flags)
            XCTAssertEqual(document.tool, .crop)
        }
        XCTAssertFalse(file.isDirty)
        try key("")
        XCTAssertEqual(document.tool, .crop, "An unassigned shortcut must not activate a retired arrow tool")
        try key("P", modifiers: .capsLock)
        try mouse(.leftMouseDown, 110, 90)
        try mouse(.leftMouseDragged, 135, 140)
        try mouse(.leftMouseUp, 160, 90)
        let stroke = try XCTUnwrap(document.state.layers.first)
        XCTAssertEqual(stroke.kind, .pen)
        XCTAssertEqual(try XCTUnwrap(stroke.via.first).y, 140, accuracy: 0.01)
        try mouse(.leftMouseDown, 100, 90)
        try mouse(.leftMouseDragged, 110, 150)
        try key("r")
        try mouse(.leftMouseUp, 120, 90)
        XCTAssertEqual(document.state.layers, [stroke], "A tool switch cancels only the in-flight gesture")
        try key("t")
        try mouse(.leftMouseDown, 100, 80)
        try mouse(.leftMouseUp, 100, 80)
        try await waitFor("Native annotation text field receives focus") {
            (window.firstResponder as? NSTextView)?.isFieldEditor == true
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        editor.insertText("拼", replacementRange: editor.markedRange())
        for letter in ["p", "r", "a"] { try key(letter) }
        XCTAssertEqual(document.textEdit?.text, "拼pra")
        XCTAssertEqual(document.tool, .text)
        try mouse(.leftMouseDown, 120, 110)
        try mouse(.leftMouseUp, 120, 110)
        XCTAssertEqual(document.textEdit?.text, "拼pra", "Clicking elsewhere cannot discard an unsubmitted label")
        let field = NSSearchField()
        host.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        for letter in ["r", "p"] { try key(letter) }
        XCTAssertEqual(field.stringValue, "rp")
        XCTAssertEqual(document.tool, .text)
        XCTAssertEqual(document.state.layers, [stroke])
        document.cancelText()
        field.removeFromSuperview()
        for width in [360, 260, 220, 150] {
            window.setContentSize(CGSize(width: width, height: 480))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertTrue(window.makeFirstResponder(scroll))
            try key("t")
            // Use the center of the actual visible document viewport, not a
            // point outside the narrowed window.
            let visible = scroll.contentView.bounds
            try mouse(.leftMouseDown, Int(visible.midX), Int(visible.midY))
            try mouse(.leftMouseUp, Int(visible.midX), Int(visible.midY))
            try await waitFor("Annotation text field focused at width \(width)") {
                (window.firstResponder as? NSTextView)?.isFieldEditor == true
            }
            let textEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
            print("ANNOTATION_WIDTH \(width) window=\(window.contentView?.bounds.width ?? -1) field=\(textEditor.frame)")
            XCTAssertGreaterThanOrEqual(textEditor.frame.width, 40, "A focused text editor must remain visible and usable")
            textEditor.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(textEditor.hasMarkedText())
            textEditor.insertText("中文", replacementRange: textEditor.markedRange())
            XCTAssertEqual(document.textEdit?.text, "中文")
            document.cancelText()
            try await waitFor("The cancelled text editor retires") {
                (window.firstResponder as? NSTextView)?.isFieldEditor != true
            }
        }
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    private final class AnnotationPointerTestWindow: NSWindow {
        var pointerLocation: CGPoint = .zero
        override var mouseLocationOutsideOfEventStream: NSPoint { pointerLocation }
    }

    func testCanvasPointerMatchesEnabledAnnotationToolsAndOptionPan() async throws {
        let previousCursor = NSCursor.current
        defer { previousCursor.set() }
        let path = try makeRoot().appendingPathComponent("pointer.png")
        let original = try png(width: 1200, height: 900)
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        let window = AnnotationPointerTestWindow(contentRect: NSRect(x: -2000, y: -2000, width: 480, height: 360),
                                                styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        host.sizingOptions = []
        window.contentView = host
        func find(_ view: NSView) -> RasterScrollView? {
            if let scroll = view as? RasterScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        try await waitFor("Mount actual annotation pointer surface") {
            host.layoutSubtreeIfNeeded()
            return find(host)?.documentView?.bounds.size == document.size
        }
        let scroll = try XCTUnwrap(find(host))
        let canvas = try XCTUnwrap(scroll.documentView)
        func event(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [],
                   offset: CGFloat = 0, at annotationPoint: CGPoint? = nil) throws -> NSEvent {
            let clip = scroll.contentView.bounds
            let point = annotationPoint.map { canvas.convert($0, to: nil) } ??
                scroll.contentView.convert(CGPoint(x: clip.midX, y: clip.midY), to: nil)
            let location = CGPoint(x: point.x + offset, y: point.y + offset)
            window.pointerLocation = location
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        func assertPointer(_ expected: NSCursor, modifiers: NSEvent.ModifierFlags = [],
                           at point: CGPoint? = nil) throws {
            NSCursor.operationNotAllowed.set()
            canvas.cursorUpdate(with: try event(.mouseMoved, modifiers: modifiers, at: point))
            XCTAssertEqual(NSCursor.current, expected, document.tool.rawValue)
        }
        document.begin()
        let permitsMutation = document.permitsMutation
        for zoom in [false, true] {
            if zoom { scroll.setZoom(2, at: CGPoint(x: 600, y: 450)) }
            else { scroll.fit() }
            for tool in ImageAnnotationTool.allCases {
                document.tool = tool
                let expected: NSCursor = switch tool {
                case .select: .arrow
                case .text: .iBeam
                default: .crosshair
                }
                try assertPointer(expected)
                try assertPointer(zoom ? .openHand : .arrow, modifiers: .option)
            }
            document.permitsMutation = { false }
            try assertPointer(zoom ? .openHand : .arrow)
            document.permitsMutation = permitsMutation
        }
        document.tool = .crop
        document.updateCrop(CGRect(x: 420, y: 310, width: 360, height: 280))
        try assertPointer(.openHand, at: CGPoint(x: 600, y: 450))
        try assertPointer(.crosshair, at: CGPoint(x: 396, y: 450))
        document.tool = .rectangle
        let count = document.state.layers.count
        let origin = scroll.contentView.bounds.origin
        canvas.mouseDown(with: try event(.leftMouseDown, modifiers: .option))
        try assertPointer(.closedHand)
        canvas.mouseDragged(with: try event(.leftMouseDragged, modifiers: .option, offset: 24))
        XCTAssertNotEqual(scroll.contentView.bounds.origin, origin)
        canvas.mouseUp(with: try event(.leftMouseUp))
        try assertPointer(.crosshair)
        XCTAssertEqual(document.state.layers.count, count)
        document.textEdit = .init(id: nil, point: .zero, text: "未提交")
        try assertPointer(.arrow)
        try assertPointer(.arrow, modifiers: .option)
        document.cancelText()
        document.finish()
        try assertPointer(.openHand)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertFalse(file.isDirty)
    }

    func testMountedTranslucentCanvasMatchesExportOnDisplayP3WithoutAFilter() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("native-color.png")
        let original = try png()
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        document.begin()
        document.tool = .filledRectangle
        document.color = .custom(red: 47, green: 138, blue: 191, alpha: 128)
        document.commitGesture(from: CGPoint(x: 20, y: 30), to: CGPoint(x: 140, y: 90))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 600, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        func find(_ view: NSView) -> PreviewScrollView? {
            if let scroll = view as? PreviewScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        try await waitFor("Mount native image canvas") {
            host.layoutSubtreeIfNeeded()
            return find(host)?.documentView?.bounds.size == document.size
        }
        let scroll = try XCTUnwrap(find(host))
        let canvas = try XCTUnwrap(scroll.documentView)
        XCTAssertFalse(document.state.hasFilters)
        let output = try await ImageAnnotationDrawing.export(document.state, source: .whole(image(original)),
            options: .init(width: 160, height: 120))
        let expected = try pixel(image(output), x: 60, y: 60)
        let display = try XCTUnwrap(CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        var painted: CGImage?
        try await waitFor("The actual native canvas must match the exported translucent pixels", timeout: .seconds(2)) {
            host.layoutSubtreeIfNeeded()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: display, flipped: false)
            canvas.draw(canvas.bounds)
            NSGraphicsContext.restoreGraphicsState()
            painted = display.makeImage()
            guard let painted, let color = try? pixel(painted, x: 60, y: 60) else { return false }
            return abs(color.redComponent - expected.redComponent) < 0.012 &&
                abs(color.greenComponent - expected.greenComponent) < 0.012 &&
                abs(color.blueComponent - expected.blueComponent) < 0.012
        }
        let actual = try pixel(XCTUnwrap(painted), x: 60, y: 60)
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.012)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.012)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.012)
        window.contentView = NSView()
        XCTAssertNil(canvas.window)
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testMountedCanvasUsesImageCoordinatesAtDifferentZoomAndNativeUndo() async throws {
        let root = try makeRoot()
        let path = root.appendingPathComponent("canvas.png")
        let original = try png(width: 600, height: 400)
        try original.write(to: path)
        let file = try await open(path)
        defer { file.retireContent() }
        let document = try XCTUnwrap(file.imageAnnotations)
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 600, height: 480),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderBack(nil)
        func find(_ view: NSView) -> PreviewScrollView? {
            if let scroll = view as? PreviewScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        func mount() async throws -> PreviewScrollView {
            let host = NSHostingView(rootView: FileViewerView(file: file).environment(\.appearsActive, true))
            host.sizingOptions = []
            window.contentView = host
            try await waitFor("Mount real annotation canvas") {
                host.layoutSubtreeIfNeeded()
                return find(host)?.documentView?.bounds.size == document.size
            }
            return try XCTUnwrap(find(host))
        }
        var scroll = try await mount()
        let action = try XCTUnwrap(scroll.accessibilityCustomActions()?.first {
            $0.name == String(localized: "Annotate Image", table: "Editor")
        })
        XCTAssertTrue(try XCTUnwrap(action.handler)())
        XCTAssertTrue(document.isEditing)
        XCTAssertTrue(scroll.undoManager === document.undoManager)
        let first = CGPoint(x: 200, y: 160), last = CGPoint(x: 260, y: 210)
        func drag(_ scroll: PreviewScrollView, from first: CGPoint, to last: CGPoint) throws {
            let canvas = try XCTUnwrap(scroll.documentView)
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            canvas.mouseDown(with: try event(.leftMouseDown, first))
            canvas.mouseDragged(with: try event(.leftMouseDragged, last))
            canvas.mouseUp(with: try event(.leftMouseUp, last))
        }
        for scale: CGFloat in [0.1, 1, 4] {
            scroll.setZoom(scale, at: first)
            document.tool = .rectangle
            try drag(scroll, from: first, to: last)
            let layer = try XCTUnwrap(document.state.layers.last)
            XCTAssertEqual(layer.start.x, first.x, accuracy: 0.01)
            XCTAssertEqual(layer.start.y, first.y, accuracy: 0.01)
            XCTAssertEqual(layer.end.x, last.x, accuracy: 0.01)
            XCTAssertEqual(layer.end.y, last.y, accuracy: 0.01)
        }
        let saved = document.state
        window.contentView = NSView()
        scroll = try await mount()
        XCTAssertTrue(scroll.undoManager === document.undoManager)
        XCTAssertEqual(document.state, saved)
        XCTAssertTrue(window.makeFirstResponder(scroll))
        XCTAssertTrue(file.canAnnotateImage)
        XCTAssertTrue(document.canMutate)
        XCTAssertTrue(document.undoManager.canUndo)
        XCTAssertTrue(window.firstResponder === scroll, "Actual responder: \(String(describing: window.firstResponder))")
        let undo = NSSelectorFromString("undo:")
        let redo = NSSelectorFromString("redo:")
        let undoItem = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: redo, keyEquivalent: "Z")
        XCTAssertTrue(scroll.responds(to: undo))
        XCTAssertTrue(scroll.responds(to: redo))
        guard let validator = scroll as? NSMenuItemValidation,
              scroll.responds(to: undo), scroll.responds(to: redo) else {
            return XCTFail("The focused native canvas must receive standard Edit menu actions")
        }
        for remaining in stride(from: 2, through: 0, by: -1) {
            XCTAssertTrue(validator.validateMenuItem(undoItem))
            _ = scroll.perform(undo, with: undoItem)
            XCTAssertEqual(document.state.layers.count, remaining)
        }
        XCTAssertFalse(file.isDirty)
        XCTAssertTrue(document.state.isEmpty)
        XCTAssertFalse(validator.validateMenuItem(undoItem))
        for remaining in 1...3 {
            XCTAssertTrue(validator.validateMenuItem(redoItem))
            _ = scroll.perform(redo, with: redoItem)
            XCTAssertEqual(document.state.layers.count, remaining)
        }
        XCTAssertEqual(document.state, saved)
        XCTAssertTrue(file.isDirty)
        XCTAssertFalse(validator.validateMenuItem(redoItem))
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(validator.validateMenuItem(undoItem))
        _ = scroll.perform(undo, with: undoItem)
        XCTAssertEqual(document.state, saved, "A nonfocused canvas must not consume Undo")
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ImageAnnotationSidecar.path(for: path.path)))
    }
}

import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

@MainActor
final class ImageAnnotationUITests: XCTestCase {
    func testEveryDrawingToolAndNativeOverflowInDarkAppearance() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\n")
        let file = fixture.root.appending(path: "Toolkit.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 820, height: 620, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 820, height: 580))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: home.root,
                                                     project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let origin = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.52))
        func cell(_ index: Int) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: CGFloat((index % 4) * 67 - 115),
                                       dy: CGFloat((index / 4) * 50 - 84)))
        }
        func draw(at index: Int) {
            let start = cell(index)
            start.click(forDuration: 0.10, thenDragTo: start.withOffset(CGVector(dx: 42, dy: 29)))
        }
        var expected: [String] = []
        for (key, kind) in [("p", "pen"), ("a", "arrow"), ("r", "rectangle"), ("e", "ellipse"),
                            ("b", "blur"), ("m", "pixelate"), ("l", "line"), ("f", "filledRectangle"),
                            ("h", "highlight"), ("s", "spotlight"), ("x", "blackout")] {
            app.typeKey(key, modifierFlags: [])
            draw(at: expected.count)
            expected.append(kind)
        }
        app.typeKey("n", modifierFlags: [])
        cell(expected.count).click()
        expected.append("number")
        let more = WorkspaceUITestSupport.element("bailey.annotation.tool.more", in: app)
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        for (label, kind) in [("Open Arrow", "openArrow"), ("Double-Headed Arrow", "doubleArrow"),
                              ("Curved Arrow", "curvedArrow")] {
            more.click()
            let item = WorkspaceUITestSupport.menuItem(label, in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.click()
            draw(at: expected.count)
            expected.append(kind)
        }
        app.typeKey("t", modifierFlags: [])
        let textStyle = WorkspaceUITestSupport.element("bailey.annotation.textStyle", in: app)
        XCTAssertTrue(textStyle.waitForExistence(timeout: 5))
        textStyle.click()
        let style = WorkspaceUITestSupport.menuItem("Dark Label", in: app)
        XCTAssertTrue(style.waitForExistence(timeout: 5))
        style.click()
        cell(expected.count).click()
        let entry = WorkspaceUITestSupport.element("bailey.annotation.text.entry", in: app)
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        app.typeText("matrix")
        XCTAssertEqual(entry.value as? String, "matrix")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(entry.waitForNonExistence(timeout: 5))
        expected.append("text")

        let saveAs = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        let cropTool = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
        let rectangle = WorkspaceUITestSupport.element("bailey.annotation.tool.rectangle", in: app)
        XCTAssertTrue(saveAs.isHittable)
        XCTAssertTrue(cropTool.isHittable)
        XCTAssertLessThan(cropTool.frame.minX, rectangle.frame.minX)
        XCTAssertEqual(cropTool.frame.midY, saveAs.frame.midY, accuracy: 4,
                       "The normal-width toolbar must remain on one row when text styles appear")
        XCTAssertLessThanOrEqual(saveAs.frame.maxY, viewer.frame.minY + 1)
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = "Image annotation toolkit: dark appearance"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.typeKey("s", modifierFlags: .command)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: sidecar.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
        let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.compactMap { $0["kind"] as? String }, expected)
        XCTAssertEqual(layers.last?["textStyle"] as? String, "darkLabel")
        XCTAssertEqual(layers.last?["text"] as? String, "matrix")
        XCTAssertEqual(try Data(contentsOf: file), original)

        let window = app.windows.firstMatch
        let normalWidth = viewer.frame.width
        let divider = try XCTUnwrap(window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.filter { $0.frame.midX < viewer.frame.midX }.max {
                $0.frame.midX < $1.frame.midX
            })
        let handle = window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: divider.frame.midX - window.frame.minX, dy: divider.frame.midY - window.frame.minY))
        handle.click(forDuration: 0.18, thenDragTo: handle.withOffset(CGVector(dx: max(70, normalWidth - 320), dy: 0)))
        XCTAssertLessThan(viewer.frame.width, normalWidth - 35)
        let crop = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
        XCTAssertTrue(crop.waitForExistence(timeout: 5))
        crop.click()
        let apply = WorkspaceUITestSupport.element("bailey.annotation.crop.apply", in: app)
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(apply.frame.maxY, viewer.frame.minY + 1,
                                 "Editing controls must not cover the crop canvas in a narrow pane")
        let narrow = XCTAttachment(screenshot: window.screenshot())
        narrow.name = "Image annotation toolbar and narrow crop viewport"
        narrow.lifetime = .keepAlways
        add(narrow)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))
    }

    func testEditObjectHandlesStyleAndInlineText() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"light\"\n")
        let file = fixture.root.appending(path: "Edit.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let original = try Data(contentsOf: file)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: home.root,
                                                     project: fixture.root)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let rectangle = WorkspaceUITestSupport.element("bailey.annotation.tool.rectangle", in: app)
        XCTAssertTrue(rectangle.waitForExistence(timeout: 5))
        rectangle.click()
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.56))
        let topLeft = center.withOffset(CGVector(dx: -60, dy: -38))
        let lowerRight = center.withOffset(CGVector(dx: 12, dy: 10))
        topLeft.click(forDuration: 0.12, thenDragTo: lowerRight)
        app.typeKey("v", modifierFlags: [])
        center.withOffset(CGVector(dx: -25, dy: -14)).click()
        lowerRight.click(forDuration: 0.12, thenDragTo: lowerRight.withOffset(CGVector(dx: 23, dy: 15)))
        app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: .shift)
        let width = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
        XCTAssertTrue(width.waitForExistence(timeout: 5))
        width.click()
        let thicker = WorkspaceUITestSupport.menuItem("4 px", in: app)
        XCTAssertTrue(thicker.waitForExistence(timeout: 5))
        thicker.click()
        app.typeKey("d", modifierFlags: .command)

        app.typeKey("t", modifierFlags: [])
        center.withOffset(CGVector(dx: -54, dy: 35)).click()
        let entry = WorkspaceUITestSupport.element("bailey.annotation.text.entry", in: app)
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(entry.frame.midY, viewer.frame.midY,
                             "Text entry belongs at the chosen point, not in the top toolbar")
        app.typeText("view")
        XCTAssertEqual(entry.value as? String, "view", entry.debugDescription)
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(entry.waitForNonExistence(timeout: 5), entry.debugDescription)
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: sidecar.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
        let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.map { $0["kind"] as? String }, ["rectangle", "rectangle", "text"])
        XCTAssertEqual(layers.last?["text"] as? String, "view")
        XCTAssertEqual(layers[0]["strokeWidth"] as? Double, 4)
        XCTAssertEqual(layers[1]["strokeWidth"] as? Double, 4)
        let start = try XCTUnwrap(layers[0]["start"] as? [CGFloat])
        let end = try XCTUnwrap(layers[0]["end"] as? [CGFloat])
        XCTAssertGreaterThan(abs(end[0] - start[0]), 144, "The on-canvas handle must change persisted geometry")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCropDraftCanCancelThenCommitAndCopyExactPixels() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Crop.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0, green: 0.7, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let original = try Data(contentsOf: file)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        let canvasCenter = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        canvasCenter.rightClick()
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(annotate.waitForNonExistence(timeout: 5))
        XCUIElement.perform(withKeyModifiers: .control) { canvasCenter.click() }
        XCTAssertTrue(annotate.waitForExistence(timeout: 5), "Control-click must open the same native image menu")
        annotate.click()

        let tool = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
        let apply = WorkspaceUITestSupport.element("bailey.annotation.crop.apply", in: app)
        let size = WorkspaceUITestSupport.element("bailey.annotation.crop.size", in: app)
        func sizeText() -> String { size.value as? String ?? size.label }
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54))
        let a = center.withOffset(CGVector(dx: 60, dy: 38))
        let b = center.withOffset(CGVector(dx: -60, dy: -28))
        func dragCrop() {
            XCTAssertTrue(tool.waitForExistence(timeout: 5))
            tool.click()
            XCTAssertTrue(apply.waitForExistence(timeout: 5))
            XCTAssertTrue(size.waitForExistence(timeout: 5))
            XCTAssertEqual(sizeText(), "640 × 480 px")
            a.click(forDuration: 0.12, thenDragTo: b)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                sizeText() != "640 × 480 px"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        }
        dragCrop()
        let menuSize = sizeText()
        XCUIElement.perform(withKeyModifiers: .control) { center.click() }
        let fit = WorkspaceUITestSupport.menuItem("Fit", in: app)
        XCTAssertTrue(fit.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(fit.waitForNonExistence(timeout: 5))
        XCTAssertEqual(sizeText(), menuSize, "A secondary click must not change the crop draft")

        let resetCrop = WorkspaceUITestSupport.element("bailey.annotation.crop.reset", in: app)
        let midpoint = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let backing = try XCTUnwrap(NSScreen.main?.backingScaleFactor)
        let imageScale = min(1 / backing, viewer.frame.width / 640, viewer.frame.height / 480)
        let nearEdge = midpoint.withOffset(CGVector(dx: -320 * imageScale + 2, dy: -34))
        func dragNearEdge(with modifiers: XCUIElement.KeyModifierFlags) throws -> Int {
            resetCrop.click()
            XCUIElement.perform(withKeyModifiers: modifiers) {
                a.click(forDuration: 0.12, thenDragTo: nearEdge)
            }
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                sizeText() != "640 × 480 px"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
            return try XCTUnwrap(sizeText().components(separatedBy: " × ").first.flatMap { Int($0) })
        }
        let snapped = try dragNearEdge(with: [])
        let temporary = try dragNearEdge(with: .command)
        XCTAssertGreaterThan(snapped, temporary, "Holding Command must keep the edge inside the image")
        XCTAssertEqual(try dragNearEdge(with: []), snapped,
                       "Releasing Command must restore default snapping on the next drag")

        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))
        dragCrop()
        let firstSize = sizeText()
        b.click(forDuration: 0.12, thenDragTo: b.withOffset(CGVector(dx: -14, dy: -8)))
        XCTAssertNotEqual(sizeText(), firstSize, "The original drag's corner remains adjustable")
        let dimensions = sizeText().replacingOccurrences(of: " px", with: "").components(separatedBy: " × ")
        let width = try XCTUnwrap(dimensions.first.flatMap { Int($0) })
        let height = try XCTUnwrap(dimensions.last.flatMap { Int($0) })
        XCTAssertLessThan(width, 640)
        XCTAssertLessThan(height, 480)
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))

        func copySize() throws -> CGSize {
            viewer.rightClick()
            let copy = WorkspaceUITestSupport.menuItem("Copy Annotated Image", in: app)
            XCTAssertTrue(copy.waitForExistence(timeout: 5))
            let clipboard = NSPasteboard.general
            let previousChange = clipboard.changeCount
            copy.click()
            let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                clipboard.changeCount != previousChange && clipboard.data(forType: .png) != nil
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 10), .completed)
            let bitmap = try XCTUnwrap(clipboard.data(forType: .png).flatMap(NSBitmapImageRep.init(data:)))
            let color = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(color.greenComponent, 0.6)
            return CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        }
        XCTAssertEqual(try copySize(), CGSize(width: width, height: height))
        center.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(try copySize(), CGSize(width: 640, height: 480))
        center.click()
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(try copySize(), CGSize(width: width, height: height))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testNativeGestureUndoSaveReopenAndCancelExportLeaveOriginalUntouched() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Annotations.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let arrow = WorkspaceUITestSupport.element("bailey.annotation.tool.arrow", in: app)
        XCTAssertTrue(arrow.waitForExistence(timeout: 5))
        arrow.click()
        let a = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.55))
        let b = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.68))
        a.click(forDuration: 0.15, thenDragTo: b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        func expectArrow(_ expected: Bool) {
            let pixels = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard viewer.exists,
                      let bitmap = NSBitmapImageRep(data: viewer.screenshot().pngRepresentation) else { return false }
                for y in stride(from: bitmap.pixelsHigh / 3, to: bitmap.pixelsHigh * 4 / 5, by: 2) {
                    for x in stride(from: bitmap.pixelsWide / 3, to: bitmap.pixelsWide * 2 / 3, by: 2) {
                        if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                           color.redComponent > 0.65, color.redComponent - color.greenComponent > 0.4,
                           color.redComponent - color.blueComponent > 0.4 { return expected }
                    }
                }
                return !expected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [pixels], timeout: 10), .completed,
                           "Expected arrow pixels: \(expected)")
        }
        expectArrow(true)
        app.typeKey("z", modifierFlags: .command)
        expectArrow(false)
        app.typeKey("z", modifierFlags: [.command, .shift])
        expectArrow(true)
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: sidecar.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
        let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.count, 1)
        XCTAssertEqual(layers.first?["kind"] as? String, "arrow")
        XCTAssertEqual(try Data(contentsOf: file), original)
        let sidecarBytes = try Data(contentsOf: sidecar)
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 10))
        row.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        expectArrow(true)
        viewer.rightClick()
        let copy = WorkspaceUITestSupport.menuItem("Copy Annotated Image", in: app)
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        let clipboard = NSPasteboard.general
        let initialClipboardVersion = clipboard.changeCount
        copy.click()
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            clipboard.changeCount != initialClipboardVersion && clipboard.data(forType: .png) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 10), .completed)
        let png = try XCTUnwrap(clipboard.data(forType: .png))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(bitmap.pixelsWide, 640)
        XCTAssertEqual(bitmap.pixelsHigh, 480)
        func containsArrow(_ bitmap: NSBitmapImageRep) -> Bool {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.redComponent > 0.65, c.redComponent - c.greenComponent > 0.4,
                       c.redComponent - c.blueComponent > 0.4 { return true }
                }
            }
            return false
        }
        XCTAssertTrue(containsArrow(bitmap), "The clipboard must contain the rendered annotation, not just the original image")
        viewer.rightClick()
        let export = WorkspaceUITestSupport.menuItem("Export Annotated Image…", in: app)
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        export.click()
        let cancel = window.sheets.firstMatch.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)),
                       [file.lastPathComponent, sidecar.lastPathComponent])

        viewer.rightClick()
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let saveAs = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        XCTAssertTrue(saveAs.waitForExistence(timeout: 5))
        XCTAssertTrue(saveAs.isHittable)
        saveAs.click()
        let proceed = window.sheets.firstMatch.buttons["Continue"]
        XCTAssertTrue(proceed.waitForExistence(timeout: 5))
        proceed.click()
        let output = fixture.root.appendingPathComponent("Annotations-annotated.png")
        try WorkspaceUITestSupport.saveFile(output, in: app, window: window)
        let exported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: output.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exported], timeout: 10), .completed)
        let exportedBitmap = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: output)))
        XCTAssertEqual(exportedBitmap.pixelsWide, 640)
        XCTAssertEqual(exportedBitmap.pixelsHigh, 480)
        XCTAssertTrue(containsArrow(exportedBitmap))

        // The native panel's overwrite confirmation is followed by the
        // document's version-bound confirmation. Both affect only this fixture.
        let previous = try Data(contentsOf: output)
        func chooseExistingExport() throws {
            let beforeSelection = try Data(contentsOf: output)
            viewer.rightClick()
            XCTAssertTrue(export.waitForExistence(timeout: 5))
            export.click()
            XCTAssertTrue(proceed.waitForExistence(timeout: 5))
            proceed.click()
            try WorkspaceUITestSupport.saveFile(output, in: app, window: window, replacing: true)
            // NSSavePanel hosts this alert in a nested, out-of-process sheet.
            let nativeReplace = window.sheets["save-panel"].descendants(matching: .button)
                .matching(identifier: "action-button-1").firstMatch
            XCTAssertTrue(nativeReplace.waitForExistence(timeout: 10))
            XCTAssertEqual(try Data(contentsOf: output), beforeSelection)
            nativeReplace.click()
            XCTAssertTrue(window.sheets["save-panel"].waitForNonExistence(timeout: 10))
            let confirmation = window.staticTexts.matching(NSPredicate(
                format: "value == %@ OR label == %@", "Replace existing export?", "Replace existing export?"
            )).firstMatch
            XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
            XCTAssertEqual(try Data(contentsOf: output), beforeSelection)
        }
        try chooseExistingExport()
        window.sheets.firstMatch.buttons["Cancel"].click()
        XCTAssertEqual(try Data(contentsOf: output), previous)
        // Use a different valid image to establish an observable replacement.
        try original.write(to: output, options: .atomic)
        try chooseExistingExport()
        window.sheets.firstMatch.buttons["Replace"].click()
        let replaced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let bytes = try? Data(contentsOf: output), bytes != original,
                  let image = NSBitmapImageRep(data: bytes) else { return false }
            return containsArrow(image)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replaced], timeout: 10), .completed)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)

        // Rename only the original through the actual Files menu; the saved
        // sidecar and the open viewer must follow it without another document.
        row.rightClick()
        let rename = WorkspaceUITestSupport.menuItem("Rename", in: app)
        XCTAssertTrue(rename.waitForExistence(timeout: 8))
        rename.click()
        let name = window.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Renamed.png")
        name.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let renamed = fixture.root.appending(path: "Renamed.png")
        let renamedSidecar = URL(fileURLWithPath: renamed.path + ".bailey-annotations.json")
        let renamedPair = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: renamed)) == original &&
                (try? Data(contentsOf: renamedSidecar)) == sidecarBytes &&
                !FileManager.default.fileExists(atPath: file.path) &&
                !FileManager.default.fileExists(atPath: sidecar.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [renamedPair], timeout: 15), .completed)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(renamed, in: window).waitForExistence(timeout: 10))
        XCTAssertFalse(tab.exists)
        expectArrow(true)
    }
}

import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

@MainActor
final class ImageAnnotationUITests: XCTestCase {
    func testTallAndWideImagesEditAtFitAndAtBothPannedEnds() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let images = [
            ("SlightlyTall.png", 740, 1120, true),
            ("Tall.png", 740, 2400, true),
            ("Wide.png", 2400, 740, false)
        ]
        for (name, width, height, tall) in images {
            let file = fixture.root.appending(path: name)
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(gray: 0.95, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(gray: 0.82, alpha: 1)
            for band in stride(from: 0, to: max(width, height), by: 200) {
                context.fill(tall ? CGRect(x: 0, y: band, width: width, height: 100)
                                  : CGRect(x: band, y: 0, width: 100, height: height))
            }
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
                file as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true, showScrollBars: "Always")
        let window = app.windows.firstMatch
        let backing = try XCTUnwrap(NSScreen.main?.backingScaleFactor)
        for (name, width, height, tall) in images {
            let file = fixture.root.appending(path: name)
            let original = try Data(contentsOf: file)
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15), name)
            row.doubleClick()
            let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
            XCTAssertTrue(viewer.waitForExistence(timeout: 10), name)
            viewer.rightClick()
            WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
            let tool = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
            XCTAssertTrue(tool.waitForExistence(timeout: 5), "Edit eligibility: \(name)")
            app.typeKey("t", modifierFlags: [])
            let entry = WorkspaceUITestSupport.element("bailey.annotation.text.entry", in: app)
            let outside = tall ? CGVector(dx: 0.04, dy: 0.55) : CGVector(dx: 0.55, dy: 0.04)
            viewer.coordinate(withNormalizedOffset: outside).click()
            XCTAssertFalse(entry.exists, "\(name): the Fit margin is not image content")
            func text(_ label: String, at unit: CGVector) {
                let textTool = WorkspaceUITestSupport.element("bailey.annotation.tool.text", in: app)
                XCTAssertTrue(textTool.isSelected || (textTool.value as? NSNumber)?.boolValue == true
                    || textTool.value as? String == "1", "\(name) \(label): Text must still be the active tool")
                viewer.coordinate(withNormalizedOffset: unit).click()
                XCTAssertTrue(entry.waitForExistence(timeout: 5), "\(name) \(label): text draft opens")
                XCTAssertTrue(entry.isHittable, "\(name) \(label): text input is inside viewport")
                XCTAssertEqual(entry.value as? String ?? "", "", "\(name) \(label): opens a new draft, not an earlier label")
                app.typeText(label)
                XCTAssertEqual(entry.value as? String, label, "\(name) \(label): text gets the keyboard")
                app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
                XCTAssertTrue(entry.waitForNonExistence(timeout: 5), "\(name) \(label): text commits")
            }
            text("Fit edge", at: tall ? CGVector(dx: 0.5, dy: 0.12) : CGVector(dx: 0.12, dy: 0.5))
            viewer.rightClick()
            WorkspaceUITestSupport.menuItem("100%", in: app).click()
            XCTAssertEqual(viewer.value as? String, "100%")
            // Keep each text placement in a different lane perpendicular to the pan.
            // On a slightly tall image, reusing one column can deliberately reopen a previous label.
            func spot(_ lane: CGFloat) -> CGVector {
                tall ? CGVector(dx: lane, dy: 0.55) : CGVector(dx: 0.45, dy: lane)
            }
            text("Actual center", at: spot(0.59))
            viewer.scroll(byDeltaX: tall ? 0 : -4800, deltaY: tall ? -4800 : 0)
            text("Actual end A", at: spot(0.46))
            viewer.scroll(byDeltaX: tall ? 0 : 4800, deltaY: tall ? 4800 : 0)
            text("Actual end B", at: spot(0.34))
            viewer.rightClick()
            WorkspaceUITestSupport.menuItem("Zoom in", in: app).click()
            XCTAssertEqual(viewer.value as? String, "125%")
            text("Zoomed", at: spot(0.24))

            app.typeKey("p", modifierFlags: [])
            let start = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.53))
            start.click(forDuration: 0.12, thenDragTo: start.withOffset(CGVector(dx: 17, dy: 10)))
            app.typeKey("v", modifierFlags: [])
            start.click()
            XCTAssertTrue(WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
                .waitForExistence(timeout: 5), "\(name): panned pen mark remains selectable")
            app.typeKey("s", modifierFlags: .command)
            let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: sidecar.path)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
            let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
            let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
            XCTAssertEqual(layers.compactMap { $0["kind"] as? String },
                           ["text", "text", "text", "text", "text", "pen"])
            XCTAssertEqual(layers.filter { $0["kind"] as? String == "text" }.compactMap { $0["text"] as? String },
                           ["Fit edge", "Actual center", "Actual end A", "Actual end B", "Zoomed"])
            let coordinateIndex = tall ? 1 : 0
            let ends = try [2, 3].map { i in
                try XCTUnwrap(layers[i]["start"] as? [CGFloat])[coordinateIndex]
            }.sorted()
            let viewportPoints = tall ? viewer.frame.height : viewer.frame.width
            let axisPixels = CGFloat(tall ? height : width)
            XCTAssertGreaterThan(ends[1] - ends[0], axisPixels - viewportPoints * backing - 55,
                                 "\(name): text is written near opposite ends of the original pixels")
            let ink = try XCTUnwrap(layers[5]["start"] as? [CGFloat])
            let lastText = try XCTUnwrap(layers[4]["start"] as? [CGFloat])
            print("PANNED_IMAGE size=\(width)×\(height) visible=\(viewportPoints)pt pannedText=\(ends)"
                + " zoomedText=\(lastText) pen=\(ink)")
            XCTAssertLessThan(abs(ink[coordinateIndex] - lastText[coordinateIndex]), viewportPoints * backing / 3)
            XCTAssertEqual(try Data(contentsOf: file), original)
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(viewer.waitForNonExistence(timeout: 10))
        }
    }

    func testNativeAnnotationToolIconsStayCompactInSimplifiedChinese() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = fixture.root.appending(path: "工具图标.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 480, height: 320, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.42, green: 0.63, blue: 0.82, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        for theme in ["light", "dark"] {
            let home = try WorkspaceUITestFixture(in: self)
            _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"\(theme)\"\n")
            let app = try WorkspaceUITestSupport.launch(in: self, language: "zh-Hans", configurationHome: home.root,
                                                         project: fixture.root, clipboardIsReadOnly: true)
            let window = app.windows.firstMatch
            let row = WorkspaceUITestSupport.fileRow(source, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            func control(_ part: String) -> XCUIElement {
                WorkspaceUITestSupport.element("bailey.annotation." + part, in: app)
            }
            func capture(_ state: String) {
                let attachment = XCTAttachment(screenshot: window.screenshot())
                attachment.name = "Native annotation toolbar zh-Hans \(theme) \(state)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
            XCTAssertTrue(viewer.waitForExistence(timeout: 10))
            let fullCanvas = viewer.frame
            XCUIElement.perform(withKeyModifiers: .control) { viewer.click() }
            let annotate = WorkspaceUITestSupport.menuItem("标注图片", in: app)
            XCTAssertTrue(annotate.waitForExistence(timeout: 5))
            annotate.click()
            let crop = control("tool.crop"), more = control("tool.more"), save = control("export")
            XCTAssertTrue(crop.waitForExistence(timeout: 5))
            XCTAssertEqual(viewer.frame, fullCanvas, "Showing the toolbar must not resize the canvas")
            XCTAssertTrue(fullCanvas.contains(crop.frame), "The toolbar should overlap the canvas")
            for element in [crop, more, save] { XCTAssertTrue(element.isHittable) }
            print("ANNOTATION_GLYPHS \(theme) crop=\(crop.frame) more=\(more.frame) save=\(save.frame)")
            capture("regular select")
            XCTAssertTrue(more.label.hasPrefix("更多"))
            XCTAssertEqual(save.label, "另存为…")
            XCTAssertGreaterThanOrEqual(min(crop.frame.height, more.frame.height), 21)
            XCTAssertLessThanOrEqual(abs(crop.frame.height - more.frame.height), 3)
            XCTAssertEqual(crop.frame.midY, more.frame.midY, accuracy: 3)
            XCTAssertEqual(crop.frame.midY, save.frame.midY, accuracy: 4)

            app.typeKey("t", modifierFlags: [])
            let size = control("fontSize"), text = control("tool.text")
            XCTAssertTrue(size.waitForExistence(timeout: 5))
            XCTAssertTrue(text.isHittable)
            XCTAssertEqual(text.label, "文字")
            capture("regular text selected")

            let width = viewer.frame.width
            let divider = try XCTUnwrap(window.otherElements.matching(identifier: "bailey.dock.divider")
                .allElementsBoundByIndex.filter { $0.frame.midX < viewer.frame.midX }.max {
                    $0.frame.midX < $1.frame.midX
                })
            let handle = window.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: divider.frame.midX - window.frame.minX, dy: divider.frame.midY - window.frame.minY))
            handle.click(forDuration: 0.18, thenDragTo: handle.withOffset(CGVector(dx: max(70, width - 320), dy: 0)))
            XCTAssertLessThan(viewer.frame.width, width - 35)
            XCTAssertTrue(more.isHittable)
            XCTAssertTrue(text.isHittable)
            capture("narrow text selected")
            more.click()
            let brush = WorkspaceUITestSupport.menuItem("自由高亮笔", in: app)
            XCTAssertTrue(brush.waitForExistence(timeout: 5))
            capture("narrow overflow")
            brush.click()
            let lock = control("freehand.canvasLock")
            XCTAssertTrue(lock.waitForExistence(timeout: 5))
            app.typeKey("v", modifierFlags: [])
            XCTAssertTrue(lock.waitForNonExistence(timeout: 5), "Native overflow returns focus to the canvas")
        }
    }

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
        XCUIElement.perform(withKeyModifiers: .control) { viewer.click() }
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
            if key == "a" {
                let arrow = WorkspaceUITestSupport.element("bailey.annotation.tool.arrow", in: app)
                XCTAssertTrue(arrow.isHittable)
                arrow.click()
                let styles = WorkspaceUITestSupport.element("bailey.annotation.arrowDirection", in: app)
                XCTAssertTrue(styles.waitForExistence(timeout: 5),
                              "Clicking the native arrow exposes its direction")
                let strokeWidth = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
                XCTAssertTrue(strokeWidth.isHittable)
                XCTAssertGreaterThanOrEqual(arrow.frame.height, 22)
                XCTAssertLessThanOrEqual(strokeWidth.frame.height, arrow.frame.height + 4)
                XCTAssertEqual(strokeWidth.frame.midY, arrow.frame.midY, accuracy: 3)
                print("ANNOTATION_CONTROLS arrow=\(arrow.frame) strokeWidth=\(strokeWidth.frame)")
                arrow.click()
                XCTAssertTrue(styles.exists, "Clicking the active tool again does not deselect it")
                app.typeKey("r", modifierFlags: [])
                XCTAssertTrue(styles.waitForNonExistence(timeout: 5),
                              "Clicking the active segment leaves shortcuts with the canvas")
                arrow.click()
                XCTAssertTrue(styles.waitForExistence(timeout: 5))
            } else {
                app.typeKey(key, modifierFlags: [])
            }
            draw(at: expected.count)
            expected.append(kind)
        }
        app.typeKey("n", modifierFlags: [])
        cell(expected.count).click()
        expected.append("number")
        let more = WorkspaceUITestSupport.element("bailey.annotation.tool.more", in: app)
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.click()
        for old in ["Open Arrow", "Double-Headed Arrow", "Curved Arrow"] {
            XCTAssertFalse(WorkspaceUITestSupport.menuItem(old, in: app).exists, old)
        }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("a", modifierFlags: [])
        let arrowStyle = WorkspaceUITestSupport.element("bailey.annotation.arrowDirection", in: app)
        for title in ["Arrow at Start", "Arrows at Both Ends", "Arrow at End"] {
            arrowStyle.click()
            let item = WorkspaceUITestSupport.menuItem(title, in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            if title == "Arrow at Start" {
                let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
                attachment.name = "Native arrow direction menu shows icons and selection"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            item.click()
            XCTAssertEqual(arrowStyle.value as? String, title)
            draw(at: expected.count)
            expected.append("arrow")
        }
        app.typeKey("t", modifierFlags: [])
        let textStyle = WorkspaceUITestSupport.element("bailey.annotation.textStyle", in: app)
        XCTAssertTrue(textStyle.waitForExistence(timeout: 5))
        textStyle.click()
        for title in ["Standard", "Rounded", "Outlined", "Mono", "Box", "Mono Box", "Rounded Box"] {
            XCTAssertTrue(WorkspaceUITestSupport.menuItem(title, in: app).exists, title)
        }
        for old in ["Plain Text", "Bold Text", "Monospaced Text", "Dark Label", "Light Label", "Color Label"] {
            XCTAssertFalse(WorkspaceUITestSupport.menuItem(old, in: app).exists, old)
        }
        let styles = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        styles.name = "Seven contextual text styles"
        styles.lifetime = .keepAlways
        add(styles)
        let style = WorkspaceUITestSupport.menuItem("Box", in: app)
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
        let fileTab = WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
        XCTAssertTrue(fileTab.exists)
        XCTAssertGreaterThanOrEqual(cropTool.frame.minY, fileTab.frame.maxY - 2)
        XCTAssertGreaterThanOrEqual(cropTool.frame.minX, viewer.frame.minX - 1)
        XCTAssertLessThanOrEqual(saveAs.frame.maxX, viewer.frame.maxX + 1)
        XCTAssertLessThanOrEqual(saveAs.frame.maxY, viewer.frame.minY + 1,
                                 "Annotation controls belong to this pane, not the window toolbar")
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
        XCTAssertEqual(layers.compactMap { $0["arrowDirection"] as? String }, ["end", "start", "both", "end"])
        XCTAssertEqual(layers.last?["textStyle"] as? String, "box")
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
        more.click()
        let line = WorkspaceUITestSupport.menuItem("Line", in: app)
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        line.click()
        app.typeKey("a", modifierFlags: [])
        XCTAssertTrue(arrowStyle.waitForExistence(timeout: 5),
                      "Selecting from More returns keyboard focus to the canvas")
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
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app).exists,
                       "Selection without an object must not offer unrelated style controls")
        let color = WorkspaceUITestSupport.element("bailey.annotation.color", in: app)
        XCTAssertFalse(color.exists)
        let emptySelection = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        emptySelection.name = "Image annotation selection without style controls"
        emptySelection.lifetime = .keepAlways
        add(emptySelection)
        let rectangle = WorkspaceUITestSupport.element("bailey.annotation.tool.rectangle", in: app)
        XCTAssertTrue(rectangle.waitForExistence(timeout: 5))
        rectangle.click()
        XCTAssertTrue(color.waitForExistence(timeout: 5))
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
        for value in [1, 3, 7, 10, 15, 25] {
            XCTAssertTrue(WorkspaceUITestSupport.menuItem("\(value) px", in: app).exists,
                          "The native thickness menu must offer all six observed widths")
        }
        let lightWidths = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        lightWidths.name = "Six visual stroke-width samples in light appearance"
        lightWidths.lifetime = .keepAlways
        add(lightWidths)
        let thicker = WorkspaceUITestSupport.menuItem("7 px", in: app)
        XCTAssertTrue(thicker.waitForExistence(timeout: 5))
        thicker.click()
        color.click()
        let blue = WorkspaceUITestSupport.element("bailey.annotation.color.blue", in: app)
        XCTAssertTrue(blue.waitForExistence(timeout: 5))
        blue.click()
        XCTAssertEqual(color.value as? String, "Blue")
        color.click()
        let palette = WorkspaceUITestSupport.element("bailey.annotation.color.palette", in: app)
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        for name in ["black", "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "white"] {
            XCTAssertTrue(WorkspaceUITestSupport.element("bailey.annotation.color." + name, in: app).isHittable, name)
        }
        let paletteImage = XCTAttachment(screenshot: palette.screenshot())
        paletteImage.name = "Ten-color annotation palette"
        paletteImage.lifetime = .keepAlways
        add(paletteImage)
        let custom = WorkspaceUITestSupport.element("bailey.annotation.color.custom", in: app)
        XCTAssertTrue(custom.isHittable)
        custom.click()
        let colors = app.windows["Colors"]
        XCTAssertTrue(colors.waitForExistence(timeout: 5), app.debugDescription)
        colors.buttons["Color Sliders"].click()
        colors.popUpButtons.firstMatch.click()
        let rgb = WorkspaceUITestSupport.menuItem("RGB Sliders", in: app)
        XCTAssertTrue(rgb.waitForExistence(timeout: 5))
        rgb.click()
        for (name, value) in [("red", "47"), ("green", "138"), ("blue", "191"), ("opacity", "50")] {
            let field = colors.textFields[name]
            XCTAssertTrue(field.waitForExistence(timeout: 5), colors.debugDescription)
            field.click()
            app.typeKey("a", modifierFlags: .command)
            field.typeText(value)
            app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        }
        colors.buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(colors.waitForNonExistence(timeout: 5))
        if palette.exists { color.click() }
        XCTAssertTrue(palette.waitForNonExistence(timeout: 5))
        WorkspaceUITestSupport.element("bailey.annotation.tool.select", in: app).click()
        XCTAssertEqual(color.value as? String, "#2F8ABF80")
        let selected = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        selected.name = "Selected image annotation with contextual styles"
        selected.lifetime = .keepAlways
        add(selected)
        app.typeKey("d", modifierFlags: .command)

        app.typeKey("t", modifierFlags: [])
        let fontSize = WorkspaceUITestSupport.element("bailey.annotation.fontSize", in: app)
        XCTAssertTrue(fontSize.waitForExistence(timeout: 5))
        XCTAssertEqual(fontSize.value as? String, "30 pt")
        XCTAssertFalse(width.exists, "Text must use a font-size control, not a stroke-width control")
        fontSize.click()
        let largerText = WorkspaceUITestSupport.menuItem("48 pt", in: app)
        XCTAssertTrue(largerText.waitForExistence(timeout: 5))
        largerText.click()
        XCTAssertEqual(fontSize.value as? String, "48 pt")
        let textPoint = center.withOffset(CGVector(dx: -54, dy: 35))
        textPoint.click()
        let entry = WorkspaceUITestSupport.element("bailey.annotation.text.entry", in: app)
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(entry.frame.midY, viewer.frame.midY,
                             "Text entry belongs at the chosen point, not in the top toolbar")
        app.typeText("v")
        let narrow = entry.frame
        app.typeText("iewx")
        XCTAssertGreaterThan(entry.frame.width, narrow.width + 4)
        XCTAssertEqual(entry.frame.minX, narrow.minX, accuracy: 2)
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        XCTAssertEqual(entry.value as? String, "view", "Backspace must edit the active text field, not delete a canvas object")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(entry.waitForNonExistence(timeout: 5), entry.debugDescription)
        app.typeKey("v", modifierFlags: [])
        textPoint.doubleClick()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertEqual(entry.value as? String, "view")
        app.typeKey("a", modifierFlags: .command)
        app.typeText("viewXtail")
        let singleLineHeight = entry.frame.height
        for _ in 0..<4 { app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: []) }
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: .shift)
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: .shift)
        XCTAssertTrue(entry.exists, "Shift+Return must not submit the annotation")
        XCTAssertEqual(entry.value as? String, "view\ntail", "A line break replaces only the selected middle character")
        app.typeText("second line ")
        XCTAssertEqual(entry.value as? String, "view\nsecond line tail", "The caret stays just after the inserted break")
        XCTAssertGreaterThan(entry.frame.height, singleLineHeight + 4)
        let inline = XCTAttachment(screenshot: viewer.screenshot())
        inline.name = "Multiline native text being edited directly on the image"
        inline.lifetime = .keepAlways
        add(inline)
        viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.75)).click()
        XCTAssertTrue(entry.waitForNonExistence(timeout: 5))
        textPoint.doubleClick()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertEqual(entry.value as? String, "view\nsecond line tail")
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Discard this")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(entry.waitForNonExistence(timeout: 5))
        let textStyle = WorkspaceUITestSupport.element("bailey.annotation.textStyle", in: app)
        XCTAssertEqual(textStyle.value as? String, "Standard")
        textStyle.click()
        WorkspaceUITestSupport.menuItem("Outlined", in: app).click()
        XCTAssertEqual(textStyle.value as? String, "Outlined")
        let outlined = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        outlined.name = "Selected outlined text retains its colored fill"
        outlined.lifetime = .keepAlways
        add(outlined)
        textStyle.click()
        WorkspaceUITestSupport.menuItem("Rounded Box", in: app).click()
        XCTAssertEqual(textStyle.value as? String, "Rounded Box")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(textStyle.value as? String, "Outlined")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(textStyle.value as? String, "Rounded Box")
        let boxed = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        boxed.name = "Selected rounded box text and font size"
        boxed.lifetime = .keepAlways
        add(boxed)
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: sidecar.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
        let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.map { $0["kind"] as? String }, ["rectangle", "rectangle", "text"])
        XCTAssertEqual(layers.last?["text"] as? String, "view\nsecond line tail")
        XCTAssertEqual(layers.last?["textStyle"] as? String, "roundedBox")
        XCTAssertEqual(try XCTUnwrap(layers.last?["strokeWidth"] as? Double) * 5, 48, accuracy: 0.0001)
        XCTAssertEqual(layers[0]["strokeWidth"] as? Double, 7)
        XCTAssertEqual(layers[1]["strokeWidth"] as? Double, 7)
        XCTAssertEqual(layers[0]["color"] as? String, "#2F8ABF80")
        XCTAssertEqual(layers[1]["color"] as? String, "#2F8ABF80")
        let start = try XCTUnwrap(layers[0]["start"] as? [CGFloat])
        let end = try XCTUnwrap(layers[0]["end"] as? [CGFloat])
        XCTAssertGreaterThan(abs(end[0] - start[0]), 144, "The on-canvas handle must change persisted geometry")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testShortArrowAndBoundaryBendStayReachableInTheCanvas() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Grip.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let canvas = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        canvas.rightClick()
        let begin = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(begin.waitForExistence(timeout: 5))
        begin.click()
        let backing = try XCTUnwrap(NSScreen.main?.backingScaleFactor)
        func magnification() -> CGFloat { min(1 / backing, canvas.frame.width / 800, canvas.frame.height / 600) }
        func at(_ point: CGPoint) -> XCUICoordinate {
            let scale = magnification()
            return canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(
                CGVector(dx: (point.x - 400) * scale, dy: (300 - point.y) * scale))
        }
        func drag(_ first: CGPoint, _ last: CGPoint) {
            at(first).click(forDuration: 0.12, thenDragTo: at(last))
        }
        func layers() -> [[String: Any]] {
            let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
            guard let bytes = try? Data(contentsOf: sidecar),
                  let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let state = json["annotations"] as? [String: Any]
            else { return [] }
            return state["layers"] as? [[String: Any]] ?? []
        }
        func saveAndWait(_ condition: @escaping ([[String: Any]]) -> Bool) {
            app.typeKey("s", modifierFlags: .command)
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(layers()) }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        }
        func anchor(_ layer: [String: Any], _ key: String) throws -> CGPoint {
            let point = try XCTUnwrap(layer[key] as? [Double])
            XCTAssertEqual(point.count, 2)
            return CGPoint(x: point[0], y: point[1])
        }

        app.typeKey("a", modifierFlags: [])
        let halfSpan = 6 / magnification()
        let shortStart = CGPoint(x: 400 - halfSpan, y: 240), shortEnd = CGPoint(x: 400 + halfSpan, y: 240)
        let shortMiddle = CGPoint(x: 400, y: 240)
        drag(shortStart, shortEnd)
        app.typeKey("v", modifierFlags: [])
        at(shortMiddle).click()
        drag(shortMiddle, CGPoint(x: 400, y: 286))
        saveAndWait { $0.count == 1 && $0[0]["curveOffset"] != nil }
        let short = try XCTUnwrap(layers().first)
        XCTAssertEqual(try anchor(short, "start").x, shortStart.x, accuracy: 2)
        XCTAssertEqual(try anchor(short, "end").x, shortEnd.x, accuracy: 2)
        XCTAssertEqual(try anchor(short, "start").y, shortStart.y, accuracy: 2)
        XCTAssertEqual(try anchor(short, "end").y, shortEnd.y, accuracy: 2)

        app.typeKey("a", modifierFlags: [])
        let start = CGPoint(x: 250, y: 190), end = CGPoint(x: 600, y: 190)
        let middle = CGPoint(x: 425, y: 190)
        drag(start, end)
        app.typeKey("v", modifierFlags: [])
        at(middle).click()
        drag(middle, CGPoint(x: 425, y: 582))
        drag(end, CGPoint(x: 650, y: 580))
        saveAndWait { state in
            state.count == 2 && ((state[1]["end"] as? [Double])?.last ?? 0) > 550
        }
        let edge = try XCTUnwrap(layers().last)
        let a = try anchor(edge, "start"), b = try anchor(edge, "end")
        let offset = try anchor(edge, "curveOffset")
        let chord = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        XCTAssertEqual(chord.y + offset.y, 600, accuracy: 0.01)
        drag(CGPoint(x: chord.x + offset.x, y: 596), chord)
        saveAndWait { $0.count == 2 && $0[1]["curveOffset"] == nil }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSingleArrowBendsChangesEndsAndReopensWithoutChangingOriginal() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Arrow.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        app.typeKey("a", modifierFlags: [])
        let direction = WorkspaceUITestSupport.element("bailey.annotation.arrowDirection", in: app)
        XCTAssertTrue(direction.waitForExistence(timeout: 5))
        XCTAssertEqual(direction.value as? String, "Arrow at End")
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.annotation.arrowStyle", in: app).exists)
        let thickness = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
        thickness.click()
        let wide = WorkspaceUITestSupport.menuItem("15 px", in: app)
        XCTAssertTrue(wide.waitForExistence(timeout: 5))
        wide.click()
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let start = center.withOffset(CGVector(dx: -90, dy: 0))
        let end = center.withOffset(CGVector(dx: 90, dy: 0))
        start.click(forDuration: 0.12, thenDragTo: end)
        app.typeKey("v", modifierFlags: [])
        center.click()
        XCTAssertEqual(direction.value as? String, "Arrow at End")
        let bentGrip = center.withOffset(CGVector(dx: 0, dy: -60))
        center.click(forDuration: 0.12, thenDragTo: bentGrip)
        direction.click()
        for name in ["Arrow at Start", "Arrow at End", "Arrows at Both Ends"] {
            XCTAssertTrue(WorkspaceUITestSupport.menuItem(name, in: app).exists, name)
        }
        for name in ["Open Arrow", "Double-Headed Arrow", "Curved Arrow", "Fancy", "Double", "Curved"] {
            XCTAssertFalse(WorkspaceUITestSupport.menuItem(name, in: app).exists, name)
        }
        WorkspaceUITestSupport.menuItem("Arrows at Both Ends", in: app).click()
        XCTAssertEqual(direction.value as? String, "Arrows at Both Ends")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(direction.value as? String, "Arrow at End")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(direction.value as? String, "Arrows at Both Ends")
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        func waitForSavedBend(_ expected: Bool) {
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let bytes = try? Data(contentsOf: sidecar),
                      let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let state = json["annotations"] as? [String: Any],
                      let layer = (state["layers"] as? [[String: Any]])?.first else { return false }
                return layer["arrowDirection"] as? String == "both"
                    && (layer["curveOffset"] != nil) == expected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        }
        bentGrip.click(forDuration: 0.12, thenDragTo: center.withOffset(CGVector(dx: 18, dy: 1)))
        app.typeKey("s", modifierFlags: .command)
        waitForSavedBend(false)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(direction.value as? String, "Arrows at Both Ends")
        app.typeKey("s", modifierFlags: .command)
        waitForSavedBend(true)
        let bytes = try Data(contentsOf: sidecar)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
        let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.count, 1)
        let layer = try XCTUnwrap(layers.first)
        XCTAssertEqual(layer["arrowDirection"] as? String, "both")
        XCTAssertNil(layer["arrowStyle"])
        let offset = try XCTUnwrap(layer["curveOffset"] as? [CGFloat])
        let savedStart = try XCTUnwrap(layer["start"] as? [CGFloat])
        let savedEnd = try XCTUnwrap(layer["end"] as? [CGFloat])
        let width = try XCTUnwrap(layer["strokeWidth"] as? CGFloat)
        XCTAssertGreaterThan(offset[1], 80, "Undoing the head change must not undo the bend")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 10))
        row.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        let backing = try XCTUnwrap(NSScreen.main?.backingScaleFactor)
        let scale = min(1 / backing, viewer.frame.width / 800, viewer.frame.height / 600)
        let chord = CGPoint(x: (savedStart[0] + savedEnd[0]) / 2, y: (savedStart[1] + savedEnd[1]) / 2)
        let curve = CGPoint(x: chord.x + offset[0], y: chord.y + offset[1])
        let viewOffset = CGVector(dx: (curve.x - 400) * scale, dy: (300 - curve.y) * scale)
        viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(viewOffset).click()
        XCTAssertTrue(direction.waitForExistence(timeout: 5), "The persisted shaft is still selectable at its bend")
        XCTAssertEqual(direction.value as? String, "Arrows at Both Ends")
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "A single arrow with two ends and its editable bend, reopened"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let saveAs = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        XCTAssertTrue(saveAs.isHittable)
        saveAs.click()
        let window = app.windows.firstMatch
        let output = fixture.root.appending(path: "Arrow-annotated.png")
        try WorkspaceUITestSupport.saveFile(output, in: app, window: window)
        let exported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: output.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exported], timeout: 10), .completed)
        let outputBytes = try Data(contentsOf: output)
        let image = try XCTUnwrap(NSBitmapImageRep(data: outputBytes))
        XCTAssertEqual(image.pixelsWide, 800)
        XCTAssertEqual(image.pixelsHigh, 600)
        let exportedPNG = XCTAttachment(data: outputBytes, uniformTypeIdentifier: UTType.png.identifier)
        exportedPNG.name = "Synthetic PNG with one curved arrow and two filled heads"
        exportedPNG.lifetime = .keepAlways
        add(exportedPNG)
        let control = CGPoint(x: chord.x + 2 * offset[0], y: chord.y + 2 * offset[1])
        let chordLength = hypot(savedEnd[0] - savedStart[0], savedEnd[1] - savedStart[1])
        let headLength = min(chordLength * 0.44, max(8, width * 4.5))
        for (i, tip) in [savedStart, savedEnd].enumerated() {
            let dx = tip[0] - control.x, dy = tip[1] - control.y, length = hypot(dx, dy)
            let side: CGFloat = i == 0 ? 1 : -1
            let x = tip[0] - (dx * 0.75 + side * dy * 0.28) / length * headLength
            let y = tip[1] - (dy * 0.75 - side * dx * 0.28) / length * headLength
            let sample = try XCTUnwrap(image.colorAt(x: Int(x), y: image.pixelsHigh - 1 - Int(y))?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(sample.redComponent - sample.greenComponent, 0.45,
                                 "The physical PNG must contain the filled head at each requested end")
            print("ANNOTATION_ARROW_PNG head=\(i) x=\(Int(x)) y=\(Int(y)) " +
                  "rgba=\(sample.redComponent),\(sample.greenComponent),\(sample.blueComponent),\(sample.alphaComponent)")
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
    }

    func testFreehandHighlighterHasItsOwnToolAndNativeCanvasLock() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Ink.png")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 700, height: 520, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 700, height: 520))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 335, y: 0, width: 12, height: 520))
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(
            file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let tool = WorkspaceUITestSupport.element("bailey.annotation.tool.freehandHighlighter", in: app)
        if tool.isHittable {
            tool.click()
        } else {
            let more = WorkspaceUITestSupport.element("bailey.annotation.tool.more", in: app)
            XCTAssertTrue(more.waitForExistence(timeout: 5))
            more.click()
            let item = WorkspaceUITestSupport.menuItem("Freehand Highlighter", in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 3), "Freehand marking is separate from the OCR rectangle")
            item.click()
        }
        let lock = WorkspaceUITestSupport.element("bailey.annotation.freehand.canvasLock", in: app)
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        XCTAssertEqual(lock.label, "Unlock Canvas")
        let crop = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
        XCTAssertEqual(crop.frame.midY, lock.frame.midY, accuracy: 4)
        let color = WorkspaceUITestSupport.element("bailey.annotation.color", in: app)
        color.click()
        WorkspaceUITestSupport.element("bailey.annotation.color.black", in: app).click()
        let width = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
        func chooseWidth(_ pixels: Int, checkChoices: Bool = false) {
            width.click()
            if checkChoices {
                for size in [2, 6, 14, 20, 30, 50] {
                    XCTAssertTrue(WorkspaceUITestSupport.menuItem("\(size) px", in: app).exists)
                }
            }
            let entry = WorkspaceUITestSupport.menuItem("\(pixels) px", in: app)
            XCTAssertTrue(entry.waitForExistence(timeout: 5))
            entry.click()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                width.value as? String == "\(pixels) px"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        }
        func drawPoint(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(CGVector(dx: x, dy: y))
        }
        func ink(_ x: CGFloat, _ y: CGFloat, _ toX: CGFloat, _ toY: CGFloat) {
            drawPoint(x, y).click(forDuration: 0.12, thenDragTo: drawPoint(toX, toY))
        }
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        chooseWidth(30, checkChoices: true)
        drawPoint(-120, 68).click() // Freehand highlighter has no single-click dot.
        ink(-115, -55, 110, -55)
        chooseWidth(14)
        ink(65, -55, 65, 34) // Begin the second stroke directly on the first while locked.
        capture("Freehand highlighter: overlapped strokes across a synthetic black stripe")

        lock.click()
        XCTAssertEqual(lock.label, "Lock Canvas")
        ink(-90, -55, -90, -25)
        XCTAssertEqual(width.value as? String, "30 px", "Unlocked ink drag selects the earlier stroke")
        capture("Unlocked highlighter: directly moved and selected original stroke")
        chooseWidth(50)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(width.value as? String, "30 px", "Undo restores the selected stroke width")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(width.value as? String, "50 px")
        ink(-112, 24, -55, 43) // This first blank drag only clears selection.
        app.typeKey("p", modifierFlags: [])
        XCTAssertEqual(lock.label, "Lock Canvas", "Both freehand tools use the same canvas lock")
        app.typeKey("h", modifierFlags: [])
        XCTAssertTrue(lock.waitForNonExistence(timeout: 5))
        XCTAssertFalse(width.exists, "The OCR/rectangle highlighter is a separate tool")
        XCUIElement.perform(withKeyModifiers: .shift) { ink(95, 20, 129, 58) }

        app.typeKey("s", modifierFlags: .command)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let bytes = try? Data(contentsOf: sidecar),
                  let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let annotations = json["annotations"] as? [String: Any],
                  let layers = annotations["layers"] as? [[String: Any]], layers.count == 3,
                  let first = layers[0]["start"] as? [Double], first.count == 2,
                  let second = layers[1]["start"] as? [Double], second.count == 2 else { return false }
            return layers.compactMap { $0["kind"] as? String } == ["freehandHighlighter", "freehandHighlighter", "highlight"]
                && layers[0]["strokeWidth"] as? Double == 25 && layers[1]["strokeWidth"] as? Double == 7
                && layers[2]["color"] as? String == "yellow" && second[1] - first[1] > 20
                && layers.prefix(2).allSatisfy { ($0["via"] as? [[Double]])?.isEmpty == false }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 10))
        row.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        drawPoint(-90, -25).click()
        XCTAssertTrue(width.waitForExistence(timeout: 5))
        XCTAssertEqual(width.value as? String, "50 px")
        capture("Freehand and rectangle highlighters after save and reopen")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCounterSettingsRecountResizeAndSurviveReopen() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Counter.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let tools = WorkspaceUITestSupport.element("bailey.annotation.tools", in: app)
        XCTAssertTrue(tools.waitForExistence(timeout: 5), "Wait for the native canvas toolbar after the context menu")
        app.typeKey("n", modifierFlags: [])
        let settings = WorkspaceUITestSupport.element("bailey.annotation.counterSettings", in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 5), "Numbered badges share an editable sequence")
        let options = WorkspaceUITestSupport.element("bailey.annotation.counterOptions", in: app)
        let start = WorkspaceUITestSupport.element("bailey.annotation.counterStart", in: app)
        let size = WorkspaceUITestSupport.element("bailey.annotation.counterSize", in: app)
        let width = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
        func openSettings() {
            settings.click()
            XCTAssertTrue(options.waitForExistence(timeout: 5))
        }
        openSettings()
        for format in ["decimal", "upper", "roman", "lower"] {
            XCTAssertTrue(WorkspaceUITestSupport.element("bailey.annotation.counterFormat." + format, in: app).isHittable)
        }
        WorkspaceUITestSupport.element("bailey.annotation.counterFormat.upper", in: app).click()
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        openSettings()
        XCTAssertEqual(start.value as? String, "1")
        let stepper = WorkspaceUITestSupport.element("bailey.annotation.counterStartStepper", in: app)
        XCTAssertTrue(stepper.isHittable)
        let increment = stepper.frame.height >= stepper.frame.width ?
            CGVector(dx: 0.5, dy: 0.25) : CGVector(dx: 0.75, dy: 0.5)
        stepper.coordinate(withNormalizedOffset: increment).click()
        XCTAssertEqual(start.value as? String, "2")
        start.click()
        app.typeKey("a", modifierFlags: .command)
        start.typeText("25")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        openSettings()
        XCTAssertEqual(start.value as? String, "25")
        let panel = XCTAttachment(screenshot: options.screenshot())
        panel.name = "Counter format, starting number and size"
        panel.lifetime = .keepAlways
        add(panel)
        size.click()
        for points in [11, 14, 20, 24, 31, 45] {
            XCTAssertTrue(WorkspaceUITestSupport.menuItem("\(points) pt", in: app).exists)
        }
        WorkspaceUITestSupport.menuItem("14 pt", in: app).click()
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        XCTAssertEqual(width.value as? String, "3 px")

        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            center.withOffset(CGVector(dx: x, dy: y))
        }
        let first = point(-112, -60)
        first.click()
        point(0, -60).click()
        point(113, -66).click(forDuration: 0.12, thenDragTo: point(126, -38))
        first.click(forDuration: 0.12, thenDragTo: point(-91, -37))
        point(70, 38).click() // A click away from a picked badge only ends its selection.
        app.typeKey("v", modifierFlags: [])
        point(0, -60).click()
        XCTAssertTrue(settings.isHittable, "Selected counter badges expose the same sequence controls")
        width.click()
        WorkspaceUITestSupport.menuItem("25 px", in: app).click()
        XCTAssertEqual(width.value as? String, "25 px")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(width.value as? String, "3 px")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(width.value as? String, "25 px")
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        let settingsAfterDelete = settings.isHittable
        app.typeKey("n", modifierFlags: [])
        let settingsAfterNumber = settings.isHittable
        point(70, 38).click()

        app.typeKey("s", modifierFlags: .command)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let data = try? Data(contentsOf: sidecar),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let annotations = json["annotations"] as? [String: Any],
                  let sequence = annotations["counterSettings"] as? [String: Any],
                  let layers = annotations["layers"] as? [[String: Any]] else { return false }
            let anchors = layers.compactMap { $0["start"] as? [Double] }
            guard anchors.count == 3, anchors.allSatisfy({ $0.count == 2 }) else { return false }
            return sequence["format"] as? String == "upper"
                && sequence["startingNumber"] as? Int == 25 && sequence["size"] as? Int == 45
                && layers.compactMap { $0["text"] as? String } == ["1", "2", "3"]
                && layers.allSatisfy { $0["kind"] as? String == "number" && ($0["start"] as? [Double]) == ($0["end"] as? [Double]) }
                && abs(anchors[0][1] - anchors[1][1]) < 5
                && anchors[0][0] < anchors[2][0] && anchors[2][0] < anchors[1][0]
        }, object: nil)
        let readback = XCTWaiter.wait(for: [saved], timeout: 10)
        if readback != .completed {
            var info = "Counter settings visible after Delete: \(settingsAfterDelete); after N: \(settingsAfterNumber)"
            if let data = try? Data(contentsOf: sidecar),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let state = json["annotations"] as? [String: Any] {
                info += "\nCounter settings: \(state["counterSettings"] ?? "missing")"
                let layers = state["layers"] as? [[String: Any]] ?? []
                info += "\nLayers: \(layers.map { $0.filter { ["kind", "start", "end", "text", "strokeWidth"].contains($0.key) } })"
            } else {
                info += "\nNo readable synthetic Counter sidecar."
            }
            XCTContext.runActivity(named: info) { _ in }
            XCTAssertEqual(readback, .completed, info)
        }
        XCTAssertFalse(settingsAfterDelete, "Deleting the selected badge clears its contextual controls")
        XCTAssertTrue(settingsAfterNumber, "Selecting Number shows the shared sequence controls again")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 10))
        row.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        app.typeKey("n", modifierFlags: [])
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(width.value as? String, "25 px")
        let badges = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        badges.name = "Y, Z and AA badges reopened from the same sequence"
        badges.lifetime = .keepAlways
        add(badges)
        openSettings()
        XCTAssertEqual(start.value as? String, "25")
        XCTAssertEqual(size.value as? String, "45 pt")
        XCTAssertEqual(settings.value as? String, "A, B, C, D …")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSpotlightShapesMoveInPlaceAndSaveAsAUnion() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Spotlight.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        app.typeKey("s", modifierFlags: [])
        let shape = WorkspaceUITestSupport.element("bailey.annotation.spotlightShape", in: app)
        XCTAssertTrue(shape.waitForExistence(timeout: 5), "Spotlight must have a contextual shape selector")
        let opacity = WorkspaceUITestSupport.element("bailey.annotation.spotlightOpacity", in: app)
        XCTAssertEqual(shape.value as? String, "Rectangle")
        XCTAssertFalse(opacity.exists, "Draw one exposed region before adjusting the image dimness")
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            center.withOffset(CGVector(dx: x, dy: y))
        }
        func draw(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
            point(x, y).click(forDuration: 0.12, thenDragTo: point(endX, endY))
        }
        func choose(_ title: String) {
            shape.click()
            let item = WorkspaceUITestSupport.menuItem(title, in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.click()
            XCTAssertEqual(shape.value as? String, title)
        }

        draw(-146, -83, -54, -12)
        XCTAssertTrue(opacity.waitForExistence(timeout: 5))
        XCTAssertEqual(opacity.value as? String, "45%")
        let crop = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
        let output = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        XCTAssertTrue(crop.isHittable && output.isHittable && opacity.isHittable)
        print("SPOTLIGHT_LAYOUT window=\(app.windows.firstMatch.frame) viewport=\(viewer.frame)"
            + " available=\(viewer.frame.width - 16) crop=\(crop.frame) slider=\(opacity.frame) save=\(output.frame)")
        XCTAssertEqual(crop.frame.midY, output.frame.midY, accuracy: 4,
                       "Spotlight controls must not wrap a normally sized toolbar")
        XCTAssertEqual(crop.frame.midY, opacity.frame.midY, accuracy: 4)
        XCTAssertLessThanOrEqual(opacity.frame.maxY, viewer.frame.minY + 1)
        shape.click()
        for title in ["Rectangle", "Rounded Rectangle", "Ellipse"] {
            XCTAssertTrue(WorkspaceUITestSupport.menuItem(title, in: app).exists, title)
        }
        let menu = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        menu.name = "Three spotlight mask samples"
        menu.lifetime = .keepAlways
        add(menu)
        WorkspaceUITestSupport.menuItem("Rounded Rectangle", in: app).click()
        draw(-94, 29, 18, -46)
        choose("Ellipse")
        draw(56, -78, 150, -8)

        draw(-122, -59, -111, -69)
        XCTAssertEqual(shape.value as? String, "Rectangle",
                       "Dragging over an existing spotlight selects and moves it without leaving the tool")
        choose("Ellipse")
        app.typeKey("v", modifierFlags: [])
        XCTAssertEqual(shape.value as? String, "Ellipse")
        XCTAssertFalse(opacity.exists, "The dimness is for the image, not the selected shape")
        app.typeKey("s", modifierFlags: [])
        XCTAssertTrue(opacity.waitForExistence(timeout: 5))
        let knob = opacity.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.5))
        knob.click(forDuration: 0.13, thenDragTo:
            opacity.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.5)))
        let adjusted = try XCTUnwrap(opacity.value as? String)
        XCTAssertNotEqual(adjusted, "45%")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(opacity.value as? String, "45%", "One Undo restores the whole native slider drag")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(opacity.value as? String, adjusted)

        app.typeKey("s", modifierFlags: .command)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let bytes = try? Data(contentsOf: sidecar),
                  let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let annotations = json["annotations"] as? [String: Any],
                  let layers = annotations["layers"] as? [[String: Any]],
                  let dimness = annotations["spotlightOpacity"] as? Double else { return false }
            return dimness > 0.45
                && layers.compactMap { $0["kind"] as? String } == ["spotlight", "spotlight", "spotlight"]
                && layers.compactMap { $0["spotlightShape"] as? String } == ["ellipse", "roundedRectangle", "ellipse"]
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 10))
        row.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        app.typeKey("s", modifierFlags: [])
        XCTAssertTrue(opacity.waitForExistence(timeout: 5))
        XCTAssertEqual(opacity.value as? String, adjusted)
        let preview = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        preview.name = "Multiple spotlight holes after save and reopen"
        preview.lifetime = .keepAlways
        add(preview)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSixVisualWidthsSupportNativeKeyboardSaveAndUndo() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Widths.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        app.typeKey("l", modifierFlags: [])
        let width = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let values = [1, 3, 7, 10, 15, 25]
        for (index, value) in values.enumerated() {
            width.click()
            let item = WorkspaceUITestSupport.menuItem("\(value) px", in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            if index == 0 {
                let menu = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
                menu.name = "Six visual stroke-width samples in the native menu"
                menu.lifetime = .keepAlways
                add(menu)
            }
            item.click()
            XCTAssertEqual(width.value as? String, "\(value) px")
            let start = center.withOffset(CGVector(dx: -110, dy: CGFloat(index * 42 - 105)))
            start.click(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 220, dy: 0)))
        }
        func waitForWidth(_ value: Int) {
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                width.value as? String == "\(value) px"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed, app.debugDescription)
        }
        width.click()
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        waitForWidth(1)
        width.click()
        for _ in 0..<6 { app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: []) }
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        waitForWidth(25)
        app.typeKey("v", modifierFlags: [])
        center.withOffset(CGVector(dx: 0, dy: -105)).click()
        XCTAssertEqual(width.value as? String, "1 px")
        width.click()
        WorkspaceUITestSupport.menuItem("15 px", in: app).click()
        XCTAssertEqual(width.value as? String, "15 px")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(width.value as? String, "1 px")
        app.typeKey("s", modifierFlags: .command)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let bytes = try? Data(contentsOf: sidecar),
                  let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let annotations = json["annotations"] as? [String: Any],
                  let layers = annotations["layers"] as? [[String: Any]] else { return false }
            return layers.compactMap { $0["strokeWidth"] as? Double } == values.map(Double.init)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        let sample = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        sample.name = "All six drawn widths and selected-line Undo"
        sample.lifetime = .keepAlways
        add(sample)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testNativeCanvasWindowZoomAndEditMenuTrackOnlyTheFocusedPane() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8,
            bytesPerRow: 0, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
        let image = try XCTUnwrap(context.makeImage())
        let files = ["Top.png", "Bottom.png"].map { fixture.root.appending(path: $0) }
        for file in files {
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        for file in files {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 15))
        }
        let first = WorkspaceUITestSupport.fileTab(files[0], in: window)
        let second = WorkspaceUITestSupport.fileTab(files[1], in: window)
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91)))
        let viewers = window.scrollViews.matching(identifier: "bailey.image.inspector")
        let split = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            viewers.count == 2 && abs(first.frame.midY - second.frame.midY) > 100
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [split], timeout: 12), .completed)
        let panes = viewers.allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }
        let top = try XCTUnwrap(panes.first), bottom = try XCTUnwrap(panes.last)
        func point(_ pane: XCUIElement, x: CGFloat = 0.5, y: CGFloat = 0.5) -> XCUICoordinate {
            pane.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        }
        func waitForZoom(_ pane: XCUIElement, fit: Bool) {
            let value = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let value = pane.value as? String
                return fit ? value == "Fit" : value?.hasSuffix("%") == true
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [value], timeout: 5), .completed)
        }
        func expectArrow(_ visible: Bool) {
            let condition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let bitmap = NSBitmapImageRep(data: top.screenshot().pngRepresentation) else { return false }
                for y in stride(from: bitmap.pixelsHigh / 4, to: bitmap.pixelsHigh * 3 / 4, by: 2) {
                    for x in stride(from: bitmap.pixelsWide / 4, to: bitmap.pixelsWide * 3 / 4, by: 2) {
                        if let sample = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                           sample.redComponent > 0.65, sample.redComponent - sample.greenComponent > 0.4,
                           sample.redComponent - sample.blueComponent > 0.4 { return visible }
                    }
                }
                return !visible
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 6), .completed)
        }
        point(top).rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let arrow = WorkspaceUITestSupport.element("bailey.annotation.tool.arrow", in: app)
        XCTAssertTrue(arrow.waitForExistence(timeout: 5))
        arrow.click()
        point(top, x: 0.43, y: 0.40).click(forDuration: 0.12, thenDragTo: point(top, x: 0.56, y: 0.59))
        expectArrow(true)
        let windowMenu = app.menuBars.menuBarItems["Window"]
        windowMenu.click()
        let zoomIn = windowMenu.menuItems["Zoom In"]
        XCTAssertTrue(zoomIn.isEnabled)
        zoomIn.click()
        waitForZoom(top, fit: false)
        waitForZoom(bottom, fit: true)
        let firstZoom = top.value as? String
        func visibleArrowCenter() -> Double? {
            guard let bitmap = NSBitmapImageRep(data: top.screenshot().pngRepresentation) else { return nil }
            var totalY = 0, count = 0
            for y in stride(from: 2, to: bitmap.pixelsHigh - 2, by: 2) {
                for x in stride(from: 2, to: bitmap.pixelsWide - 2, by: 2) {
                    if let sample = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       sample.redComponent > 0.65, sample.redComponent - sample.greenComponent > 0.4,
                       sample.redComponent - sample.blueComponent > 0.4 { totalY += y; count += 1 }
                }
            }
            return count > 4 ? Double(totalY) / Double(count) : nil
        }
        let arrowY = try XCTUnwrap(visibleArrowCenter())
        XCUIElement.perform(withKeyModifiers: .option) {
            point(top, y: 0.55).click(forDuration: 0.12, thenDragTo: point(top, y: 0.32))
        }
        let panned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            visibleArrowCenter().map { abs($0 - arrowY) > 6 } ?? false
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [panned], timeout: 6), .completed, "Option drag must pan the original arrow")
        point(bottom).click()
        app.typeKey("+", modifierFlags: .command)
        waitForZoom(bottom, fit: false)
        XCTAssertEqual(top.value as? String, firstZoom)
        app.typeKey("0", modifierFlags: .command)
        waitForZoom(bottom, fit: true)
        XCTAssertEqual(top.value as? String, firstZoom)
        point(top, x: 0.50, y: 0.53).click()
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let undo = edit.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Undo")).firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 5), edit.debugDescription)
        XCTAssertTrue(undo.isEnabled)
        undo.click()
        expectArrow(false)
        edit.click()
        let redo = edit.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Redo")).firstMatch
        XCTAssertTrue(redo.waitForExistence(timeout: 5), edit.debugDescription)
        XCTAssertTrue(redo.isEnabled)
        redo.click()
        expectArrow(true)
        waitForZoom(bottom, fit: true)
    }

    func testCropCancelApplyCopyAndExportKeepExactPixels() throws {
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
        let saveAs = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        XCTAssertTrue(saveAs.isHittable)
        saveAs.click()
        let cropped = fixture.root.appending(path: "Crop-annotated.png")
        try WorkspaceUITestSupport.saveFile(cropped, in: app, window: app.windows.firstMatch)
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: cropped.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
        let bytes = try Data(contentsOf: cropped)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: bytes))
        XCTAssertEqual(bitmap.pixelsWide, width)
        XCTAssertEqual(bitmap.pixelsHigh, height)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)).greenComponent, 0.6)
        print("ANNOTATION_CROPPED_PNG \(bitmap.pixelsWide)×\(bitmap.pixelsHigh)")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testRedactionHasOneContextualStylePickerAndAnIndependentStrengthSlider() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "Mask.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 720, height: 520, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 720, height: 520))
        context.setFillColor(gray: 0.10, alpha: 1)
        for x in stride(from: 0, to: 720, by: 24) {
            context.fill(CGRect(x: x, y: 0, width: 12, height: 520))
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let viewer = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        let annotate = WorkspaceUITestSupport.menuItem("Annotate Image", in: app)
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        app.typeKey("m", modifierFlags: [])
        let style = WorkspaceUITestSupport.element("bailey.annotation.redactionStyle", in: app)
        let strength = WorkspaceUITestSupport.element("bailey.annotation.redactionStrength", in: app)
        XCTAssertTrue(style.waitForExistence(timeout: 5), "There is a contextual Redaction Style for the existing M shortcut")
        XCTAssertTrue(strength.waitForExistence(timeout: 5))
        XCTAssertEqual(style.value as? String, "Pixelate")
        XCTAssertEqual(strength.value as? String, "10")
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app).exists)
        let redact = WorkspaceUITestSupport.element("bailey.annotation.tool.pixelate", in: app)
        let crop = WorkspaceUITestSupport.element("bailey.annotation.tool.crop", in: app)
        XCTAssertTrue(redact.isHittable)
        XCTAssertEqual(redact.label, "Redact")
        XCTAssertEqual(crop.frame.midY, strength.frame.midY, accuracy: 4)
        let more = WorkspaceUITestSupport.element("bailey.annotation.tool.more", in: app)
        more.click()
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Blur", in: app).exists)
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Blackout", in: app).exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(CGVector(dx: x, dy: y))
        }
        func draw(_ x: CGFloat, _ y: CGFloat, _ ex: CGFloat, _ ey: CGFloat) {
            point(x, y).click(forDuration: 0.11, thenDragTo: point(ex, ey))
        }
        func expectValue(_ element: XCUIElement, _ value: String) {
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                element.value as? String == value
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed, value)
        }
        func choose(_ value: String) {
            style.click()
            for choice in ["Pixelate", "Blur", "Blackout"] {
                XCTAssertTrue(WorkspaceUITestSupport.menuItem(choice, in: app).exists, choice)
            }
            XCTAssertFalse(WorkspaceUITestSupport.menuItem("Blur (secure)", in: app).exists)
            WorkspaceUITestSupport.menuItem(value, in: app).click()
            expectValue(style, value)
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        app.typeKey("x", modifierFlags: [])
        expectValue(style, "Blackout")
        XCTAssertFalse(strength.exists)
        draw(-120, -64, -38, -14)
        draw(33, -64, 114, -14)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        func layers() -> [[String: Any]] {
            guard let data = try? Data(contentsOf: sidecar),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let document = json["annotations"] as? [String: Any],
                  let entries = document["layers"] as? [[String: Any]] else { return [] }
            return entries
        }
        func save(_ kinds: [String]) {
            app.typeKey("s", modifierFlags: .command)
            let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                layers().compactMap { $0["kind"] as? String } == kinds
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
        }
        save(["blackout", "blackout"])
        let originals = layers()
        XCTAssertEqual(originals.count, 2)

        app.typeKey("v", modifierFlags: [])
        point(-79, -39).click()
        choose("Pixelate")
        XCTAssertTrue(strength.waitForExistence(timeout: 5))
        expectValue(strength, "10")
        app.typeKey("z", modifierFlags: .command)
        expectValue(style, "Blackout")
        XCTAssertTrue(strength.waitForNonExistence(timeout: 5))
        app.typeKey("z", modifierFlags: [.command, .shift])
        expectValue(style, "Pixelate")
        expectValue(strength, "10")
        let knob = strength.coordinate(withNormalizedOffset: CGVector(dx: 0.27, dy: 0.5))
        knob.click(forDuration: 0.12, thenDragTo:
            strength.coordinate(withNormalizedOffset: CGVector(dx: 0.83, dy: 0.5)))
        let changed = try XCTUnwrap(strength.value as? String)
        XCTAssertGreaterThan(try XCTUnwrap(Double(changed)), 18)
        XCTAssertLessThan(try XCTUnwrap(Double(changed)), 30)
        app.typeKey("z", modifierFlags: .command)
        expectValue(strength, "10")
        app.typeKey("z", modifierFlags: [.command, .shift])
        expectValue(strength, changed)
        capture("Only the selected first redaction changed; the other remains opaque")

        XCUIElement.perform(withKeyModifiers: .shift) { point(74, -39).click() }
        expectValue(style, "Mixed Styles")
        style.click()
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Pixelate", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Mixed Styles", in: app).exists,
                       "Mixed selection is a state, not a new redaction style")
        capture("Native redaction menu shows only actual choices for mixed selection")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        expectValue(style, "Mixed Styles")
        save(["pixelate", "blackout"])

        redact.click()
        expectValue(style, "Pixelate")
        choose("Blur")  // No selected mask: this is a default for a new rectangle.
        draw(-105, 25, -29, 74)
        draw(-67, 49, -55, 60)
        draw(-93, 36, -110, 25)
        expectValue(style, "Blur")
        save(["pixelate", "blackout", "blur"])
        let saved = layers()
        XCTAssertEqual(saved[0]["id"] as? String, originals[0]["id"] as? String)
        XCTAssertEqual(saved[0]["start"] as? [Double], originals[0]["start"] as? [Double])
        XCTAssertEqual(saved[1]["id"] as? String, originals[1]["id"] as? String)
        XCTAssertEqual(saved[1]["start"] as? [Double], originals[1]["start"] as? [Double])
        XCTAssertEqual(saved[1]["end"] as? [Double], originals[1]["end"] as? [Double])
        XCTAssertEqual(saved[1]["strokeWidth"] as? Double, originals[1]["strokeWidth"] as? Double)
        let blurStart = try XCTUnwrap(saved[2]["start"] as? [Double])
        let blurEnd = try XCTUnwrap(saved[2]["end"] as? [Double])
        let backing = try XCTUnwrap(NSScreen.main?.backingScaleFactor)
        let imageScale = min(1 / backing, viewer.frame.width / 720, viewer.frame.height / 520)
        XCTAssertGreaterThan((blurEnd[0] - blurStart[0]) * imageScale, 84,
                             "The selected new mask accepts a corner resize")
        XCTAssertEqual((blurEnd[0] - 360) * imageScale, -17, accuracy: 4,
                       "The active redaction tool moves the selected rectangle before resizing it")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 10))
        row.doubleClick()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        viewer.rightClick()
        WorkspaceUITestSupport.menuItem("Annotate Image", in: app).click()
        point(73, -39).click()
        expectValue(style, "Blackout")
        XCTAssertFalse(strength.exists)
        point(-79, -39).click()
        expectValue(style, "Pixelate")
        expectValue(strength, changed)
        capture("Pixelate, untouched blackout and blur after reopening")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testOpaqueBlackoutCoversTheLastStrokeInActualCopyAndExportedPNG() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appending(path: "SyntheticStripes.png")
        let width = 720, height = 520
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for x in stride(from: 0, to: width, by: 18) {
            context.setFillColor(gray: x.isMultiple(of: 36) ? 1 : 0.1, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 18, height: height))
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: file)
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
        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func drag(_ a: CGVector, _ b: CGVector) {
            center.withOffset(a).click(forDuration: 0.12, thenDragTo: center.withOffset(b))
        }
        app.typeKey("x", modifierFlags: [])
        drag(CGVector(dx: -59, dy: -43), CGVector(dx: 59, dy: 43))
        app.typeKey("l", modifierFlags: [])
        let thickness = WorkspaceUITestSupport.element("bailey.annotation.strokeWidth", in: app)
        XCTAssertTrue(thickness.waitForExistence(timeout: 5))
        thickness.click()
        let thickLine = WorkspaceUITestSupport.menuItem("25 px", in: app)
        XCTAssertTrue(thickLine.waitForExistence(timeout: 5))
        thickLine.click()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            thickness.value as? String == "25 px"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        drag(CGVector(dx: -129, dy: 0), CGVector(dx: 129, dy: 0))
        app.typeKey("s", modifierFlags: .command)
        let sidecar = URL(fileURLWithPath: file.path + ".bailey-annotations.json")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: sidecar.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        let sidecarBytes = try Data(contentsOf: sidecar)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: sidecarBytes) as? [String: Any])
        let annotations = try XCTUnwrap(json["annotations"] as? [String: Any])
        let layers = try XCTUnwrap(annotations["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.compactMap { $0["kind"] as? String }, ["blackout", "line"])
        func anchor(_ layer: Int, _ key: String) throws -> CGPoint {
            let point = try XCTUnwrap(layers[layer][key] as? [Double])
            XCTAssertEqual(point.count, 2)
            return CGPoint(x: point[0], y: point[1])
        }
        let a = try anchor(0, "start"), b = try anchor(0, "end"), line = try anchor(1, "start")
        let mask = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                          width: abs(a.x - b.x), height: abs(a.y - b.y))
        XCTAssertGreaterThan(mask.width, 100)
        XCTAssertGreaterThan(mask.height, 75)
        XCTAssertTrue(mask.contains(CGPoint(x: mask.midX, y: line.y)))
        XCTAssertLessThan(line.x, mask.minX - 35)

        func check(_ bytes: Data, from action: String) throws {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
            let image = try XCTUnwrap(NSBitmapImageRep(data: bytes))
            XCTAssertEqual(image.pixelsWide, width)
            XCTAssertEqual(image.pixelsHigh, height)
            let rect = mask.insetBy(dx: 2, dy: 2)
            XCTAssertGreaterThan(rect.width, 22)
            XCTAssertGreaterThan(rect.height, 22)
            var maximum: CGFloat = 0, minimumAlpha: CGFloat = 1
            for sourceY in Int(ceil(rect.minY))..<Int(floor(rect.maxY)) {
                for x in Int(ceil(rect.minX))..<Int(floor(rect.maxX)) {
                    let p = try XCTUnwrap(image.colorAt(x: x, y: image.pixelsHigh - 1 - sourceY)?.usingColorSpace(.sRGB))
                    maximum = max(maximum, p.redComponent, p.greenComponent, p.blueComponent)
                    minimumAlpha = min(minimumAlpha, p.alphaComponent)
                }
            }
            XCTAssertEqual(maximum, 0, "The entire mask interior must be covered by solid black")
            XCTAssertEqual(minimumAlpha, 1, accuracy: 0.001)
            let p = try XCTUnwrap(image.colorAt(
                x: Int((line.x + mask.minX) / 2),
                y: image.pixelsHigh - 1 - Int(line.y))?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(p.redComponent - p.greenComponent, 0.45,
                                 "The later stroke must still be visible outside the mask")
            print("Blackout \(action) PNG \(image.pixelsWide)×\(image.pixelsHigh) interior_RGB_max=\(maximum)")
            let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: UTType.png.identifier)
            attachment.name = "Synthetic blackout \(action) PNG"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        viewer.rightClick()
        let copy = WorkspaceUITestSupport.menuItem("Copy Annotated Image", in: app)
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        let clipboard = NSPasteboard.general
        let previousClipboardVersion = clipboard.changeCount
        copy.click()
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            clipboard.changeCount != previousClipboardVersion && clipboard.data(forType: .png) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 10), .completed)
        try check(XCTUnwrap(clipboard.data(forType: .png)), from: "Copy")

        let saveAs = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        XCTAssertTrue(saveAs.isHittable)
        saveAs.click()
        let exported = fixture.root.appendingPathComponent("SyntheticStripes-annotated.png")
        try WorkspaceUITestSupport.saveFile(exported, in: app, window: window)
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: exported.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
        try check(Data(contentsOf: exported), from: "Save As")
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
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
        func arrowPixel() -> CGVector? {
            guard viewer.exists, let bitmap = NSBitmapImageRep(data: viewer.screenshot().pngRepresentation) else { return nil }
            for y in stride(from: bitmap.pixelsHigh / 3, to: bitmap.pixelsHigh * 4 / 5, by: 2) {
                for x in stride(from: bitmap.pixelsWide / 3, to: bitmap.pixelsWide * 2 / 3, by: 2) {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       color.redComponent > 0.65, color.redComponent - color.greenComponent > 0.4,
                       color.redComponent - color.blueComponent > 0.4 {
                        return CGVector(dx: (CGFloat(x) + 0.5) / CGFloat(bitmap.pixelsWide),
                                        dy: (CGFloat(y) + 0.5) / CGFloat(bitmap.pixelsHigh))
                    }
                }
            }
            return nil
        }
        func expectArrow(_ expected: Bool) {
            let pixels = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                viewer.exists && (arrowPixel() != nil) == expected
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
        let layerGeometry = layers.map { [$0["kind"] ?? "?", $0["start"] ?? "?", $0["end"] ?? "?"] }
        XCTAssertEqual(layers.count, 1, "One drag followed by Undo/Redo: \(layerGeometry)")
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
        let destinationSheet = window.sheets.firstMatch
        XCTAssertTrue(destinationSheet.buttons["OKButton"].waitForExistence(timeout: 10))
        XCTAssertFalse(destinationSheet.buttons["Continue"].exists)
        for label in ["Pixel width", "Pixel height", "DPI"] {
            XCTAssertFalse(destinationSheet.textFields[label].exists, "\(label) is not a save option")
        }
        for label in ["Color space", "Background"] {
            XCTAssertFalse(destinationSheet.popUpButtons[label].exists, "\(label) is not a save option")
        }
        let cancel = destinationSheet.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
            "CancelButton", "Cancel")).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertTrue(destinationSheet.waitForNonExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)),
                       [file.lastPathComponent, sidecar.lastPathComponent])

        viewer.rightClick()
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        export.click()
        let unsafeDestination = window.sheets.firstMatch
        XCTAssertTrue(unsafeDestination.buttons["OKButton"].waitForExistence(timeout: 10))
        let exportName = unsafeDestination.textFields.matching(NSPredicate(format: "value IN %@",
            ["Annotations-annotated", "Annotations-annotated.png"])).firstMatch
        XCTAssertTrue(exportName.waitForExistence(timeout: 5))
        exportName.click()
        exportName.typeKey("a", modifierFlags: .command)
        exportName.typeText(file.lastPathComponent)
        try WorkspaceUITestSupport.saveFile(file, in: app, window: window, replacing: true)
        let systemReplace = window.sheets["save-panel"].descendants(matching: .button)
            .matching(identifier: "action-button-1").firstMatch
        XCTAssertTrue(systemReplace.waitForExistence(timeout: 10))
        systemReplace.click()
        let refusal = window.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@",
            "Could not export image.", "Could not export image.")).firstMatch
        XCTAssertTrue(refusal.waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        let dismissFailure = window.buttons["OK"].firstMatch
        XCTAssertTrue(dismissFailure.waitForExistence(timeout: 5))
        dismissFailure.click()
        XCTAssertTrue(refusal.waitForNonExistence(timeout: 5))

        viewer.rightClick()
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.click()
        let saveAs = WorkspaceUITestSupport.element("bailey.annotation.export", in: app)
        XCTAssertTrue(saveAs.waitForExistence(timeout: 5))
        XCTAssertTrue(saveAs.isHittable)
        saveAs.click()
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
        let select = WorkspaceUITestSupport.element("bailey.annotation.tool.select", in: app)
        let direction = WorkspaceUITestSupport.element("bailey.annotation.arrowDirection", in: app)
        XCTAssertTrue(select.isHittable)
        select.click()
        XCTAssertFalse(direction.exists)
        viewer.coordinate(withNormalizedOffset: try XCTUnwrap(arrowPixel())).click()
        XCTAssertTrue(direction.waitForExistence(timeout: 5), "The renamed image's visible arrow can be selected without remounting")
    }
}

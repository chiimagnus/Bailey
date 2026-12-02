import AppKit
import Foundation
import XCTest

@MainActor
final class SourceFoldingUITests: XCTestCase {
    func testJSONChevronsNestedStateFindAndMenuPreserveActualDocument() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "{\r\n  \"acquisition\": {\r\n    \"bar\": {\r\n      \"shots\": [\r\n        \"hidden-needle\",\r\n        \"中文 👋\"\r\n      ]\r\n    },\r\n    \"speed\": 42\r\n  },\r\n  \"next\": {\r\n    \"value\": 1\r\n  }\r\n}\r\n"
        let file = try fixture.file("acquisition.json", text: original)
        let other = try fixture.file("neighbor.txt", text: "unchanged\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let editor = window.textViews.firstMatch
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        func open(_ url: URL) {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(url, in: window).waitForExistence(timeout: 10))
        }
        func fold(_ line: Int) -> XCUIElement { window.buttons["bailey.editor.fold.\(line)"] }
        func expect(_ element: XCUIElement, label: String) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                element.exists && element.label == label
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        }
        func screenshot(_ name: String) {
            let capture = XCTAttachment(screenshot: window.screenshot())
            capture.name = name
            capture.lifetime = .keepAlways
            add(capture)
        }
        open(file)
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertTrue(fold(1).waitForExistence(timeout: 15))
        XCTAssertTrue(fold(3).exists)
        expect(fold(1), label: "Fold, 1")
        screenshot("JSON expanded native source")
        fold(3).click()
        expect(fold(3), label: "Unfold, 3")
        XCTAssertFalse(fold(4).exists)
        fold(1).click()
        expect(fold(1), label: "Unfold, 1")
        XCTAssertFalse(fold(3).exists)
        XCTAssertEqual(editor.value as? String, original)
        screenshot("JSON collapsed with original line numbers")
        fold(1).click()
        expect(fold(3), label: "Unfold, 3")
        XCTAssertFalse(fold(4).exists, "Expanding the parent retains a nested fold")
        open(other)
        WorkspaceUITestSupport.fileTab(file, in: window).click()
        expect(fold(3), label: "Unfold, 3")
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.typeText("hidden-needle")
        let count = window.staticTexts["bailey.find.count"]
        let found = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label) == "1 of 1"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [found], timeout: 10), .completed)
        expect(fold(3), label: "Fold, 3")
        XCTAssertTrue(fold(4).exists, "Find must reveal the actual hidden source, not a mirror buffer")
        query.typeKey(.escape, modifierFlags: [])
        editor.click()
        app.menuBars.menuBarItems["Edit"].click()
        app.menuItems["Folding"].hover()
        let collapseAll = app.menuItems["Fold All"]
        XCTAssertTrue(collapseAll.waitForExistence(timeout: 5))
        XCTAssertTrue(collapseAll.isEnabled)
        collapseAll.click()
        expect(fold(1), label: "Unfold, 1")
        app.menuBars.menuBarItems["Edit"].click()
        app.menuItems["Folding"].hover()
        app.menuItems["Unfold All"].click()
        expect(fold(3), label: "Fold, 3")
        app.typeKey("s", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, original)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "unchanged\n")
    }


    func testSourceFindRailMatchesTheOverlayThumbTrailingEdge() throws {
        try verifySourceFindRailMatchesTheNativeThumb(showScrollBars: "WhenScrolling")
    }

    func testSourceFindRailMatchesTheLegacyThumbTrailingEdge() throws {
        try verifySourceFindRailMatchesTheNativeThumb(showScrollBars: "Always")
    }

    private func verifySourceFindRailMatchesTheNativeThumb(showScrollBars: String) throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\n")
        let text = (0..<800).map { [95, 400, 670].contains($0) ? "needle \($0)\n" : "line \($0)\n" }.joined()
        let file = try fixture.file("Long scroll.txt", text: text)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root, clipboardIsReadOnly: true,
            showScrollBars: showScrollBars)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 8))
        query.typeText("needle")
        let count = window.staticTexts["bailey.find.count"]
        let found = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label).hasSuffix(" of 3")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [found], timeout: 8), .completed)
        let scroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        scroll.scroll(byDeltaX: 0, deltaY: -1850)
        let bar = try XCTUnwrap(scroll.scrollBars.allElementsBoundByIndex.first { $0.frame.height > $0.frame.width * 3 })
        bar.hover()
        let shot = window.screenshot()
        let image = XCTAttachment(screenshot: shot)
        image.name = "原生垂直滑块与搜索标记 \(showScrollBars)"
        image.lifetime = .keepAlways
        add(image)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(shot.image.tiffRepresentation)))
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        let bounds = bar.frame.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        let rows = Int((bounds.minY + 36) * scale)..<Int((bounds.maxY - 12) * scale)
        let columns = Int(bounds.minX * scale)..<Int(bounds.maxX * scale)
        var greyEdge: Int?
        var marksEdge: Int?
        for x in columns {
            var grey = 0, marks = 0
            for y in rows {
                guard let rgb = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let spread = max(rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
                    - min(rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
                if spread < 0.10 && rgb.redComponent > 0.30 { grey += 1 }
                if rgb.redComponent > 0.75 && rgb.greenComponent > 0.20 && rgb.blueComponent < 0.35 { marks += 1 }
            }
            if grey > 10 { greyEdge = x }
            if marks > 5 { marksEdge = x }
        }
        let thumb = try XCTUnwrap(greyEdge, "The original native scroller thumb must be visible")
        let marker = try XCTUnwrap(marksEdge, "The Find marks must be visible on the scroller")
        print("NATIVE_SCROLL_EDGE style=\(showScrollBars) scale=\(scale) thumb=\(thumb) marker=\(marker)")
        XCTAssertEqual(Double(marker), Double(thumb), accuracy: 1,
                       "Right edges of the actual native thumb and colored marks must share a pixel")
        XCTAssertEqual(try Data(contentsOf: file), Data(text.utf8))
    }

    func testOverviewDoesNotObscureNativeWorkspacePanels() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "{\n  \"title\": \"Real source pixels\",\n  \"rows\": [\n    11,\n    22\n  ]\n}\n"
        let source = try fixture.file("Native source.json", text: original)
        let markdown = try fixture.file("Native preview.md", text: "# Visible preview heading\n\nNative preview body remains visible.\n")
        try fixture.initializeGit()
        let changed = original.replacingOccurrences(of: "Real source", with: "Visible source")
        try changed.write(to: source, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let sourceRow = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(sourceRow.waitForExistence(timeout: 15))
        sourceRow.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let initial = editor.frame.intersection(window.frame)
        try assertInk(in: CGRect(x: initial.minX + 8, y: initial.minY + 2, width: 230, height: 110),
                      of: window, "source on first open")
        try assertInk(in: sourceRow.frame.insetBy(dx: 6, dy: 2), of: window, "File Manager row")

        let panel = app.menuBars.menuBarItems["Panel"]
        XCTAssertTrue(panel.exists)
        panel.click()
        let projectsMenu = WorkspaceUITestSupport.menuItem("Projects", in: app)
        XCTAssertTrue(projectsMenu.waitForExistence(timeout: 5))
        projectsMenu.click()
        let project = window.buttons["bailey.project.row"].firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 15))
        try assertInk(in: project.frame.insetBy(dx: 6, dy: 2), of: window, "Projects row beside source")

        app.typeKey("g", modifierFlags: [.command, .shift])
        let git = WorkspaceUITestSupport.fileRow(source, in: window, relativeTo: fixture.root)
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        try assertInk(in: git.frame.insetBy(dx: 6, dy: 2), of: window, "Git Changes row beside source")

        app.typeKey("e", modifierFlags: [.command, .shift])
        let previewRow = WorkspaceUITestSupport.fileRow(markdown, in: window)
        XCTAssertTrue(previewRow.waitForExistence(timeout: 15))
        previewRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(markdown, in: window).waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let title = preview.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.visible-preview-heading").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        try assertInk(in: title.frame.intersection(preview.frame), of: window, "Markdown preview heading")

        app.typeKey("t", modifierFlags: .command)
        let center = window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58))
        center.click()
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let receipt = fixture.root.appendingPathComponent("terminal.receipt")
        app.typeText("printf 'VISIBLE_TERMINAL_OUTPUT_0123456789\\n'; printf 'terminal-ready' > '\(receipt.path)'")
        app.typeKey(.return, modifierFlags: [])
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: receipt, encoding: .utf8)) == "terminal-ready"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        let w = window.frame
        try assertInk(in: CGRect(x: w.minX + w.width * 0.27, y: w.minY + 70,
                                width: w.width * 0.30, height: 160), of: window, "Terminal prompt and output")
        XCTAssertEqual(try Data(contentsOf: source), Data(changed.utf8))
    }

    private func assertInk(in requested: CGRect, of window: XCUIElement, _ phase: String,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let frame = window.frame
        let crop = requested.intersection(frame)
        XCTAssertFalse(crop.isEmpty, phase, file: file, line: line)
        guard !crop.isEmpty else { return }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: window.screenshot().pngRepresentation))
        let sx = CGFloat(bitmap.pixelsWide) / frame.width
        let sy = CGFloat(bitmap.pixelsHigh) / frame.height
        let left = max(0, Int((crop.minX - frame.minX) * sx))
        let top = max(0, Int((crop.minY - frame.minY) * sy))
        let right = min(bitmap.pixelsWide, Int((crop.maxX - frame.minX) * sx))
        let bottom = min(bitmap.pixelsHigh, Int((crop.maxY - frame.minY) * sy))
        var counts: [Int: Int] = [:]
        for y in stride(from: top, to: bottom, by: 2) {
            for x in stride(from: left, to: right, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = Int((color.redComponent * 31).rounded())
                let g = Int((color.greenComponent * 31).rounded())
                let b = Int((color.blueComponent * 31).rounded())
                counts[(r << 10) | (g << 5) | b, default: 0] += 1
            }
        }
        let background = counts.max { $0.value < $1.value }?.key ?? 0
        let ink = counts.reduce(0) { sum, entry in
            let difference = [0, 5, 10].map { abs((entry.key >> $0 & 31) - (background >> $0 & 31)) }.max() ?? 0
            return sum + (difference >= 6 ? entry.value : 0)
        }
        print("VISIBLE_WORKSPACE_PIXELS \(phase) \(ink)")
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = "Visible " + phase
        capture.lifetime = .keepAlways
        add(capture)
        XCTAssertGreaterThan(ink, 24, phase + " has no visible ink", file: file, line: line)
    }

    func testSwiftSourceUsesTheSameNativeFoldingControl() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "func first() {\n    let title = \"Source\"\n    print(title)\n}\n\nfunc second() {\n    print(42)\n}\n"
        let file = try fixture.file("fold.swift", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let first = window.buttons["bailey.editor.fold.1"]
        let second = window.buttons["bailey.editor.fold.6"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertTrue(second.exists)
        let before = second.frame.minY
        first.click()
        let projected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            first.label == "Unfold, 1" && second.exists && second.frame.minY < before - 15
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [projected], timeout: 10), .completed)
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = "Swift native folded source"
        capture.lifetime = .keepAlways
        add(capture)
        first.click()
        XCTAssertEqual(window.textViews.firstMatch.value as? String, original)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
    }
}

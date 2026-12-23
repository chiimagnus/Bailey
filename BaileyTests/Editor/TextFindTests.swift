import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class TextFindTests: XCTestCase {
    private func withEditor(_ text: String, _ body: @MainActor (NativeCodeTextView, TextFind) async throws -> Void) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data(text.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 600, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.contentView = nil
            window.close()
            file.retireContent()
        }
        try await settle {
            host.layoutSubtreeIfNeeded()
            return file.textView != nil
        }
        let editor = try XCTUnwrap(file.textView)
        let find = file.textFind
        file.textFind.present()
        try await body(editor, find)
    }

    private func settle(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "TextFindTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Find did not settle"])
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testRepeatedFindUsesCurrentSourceSelectionWithoutSeedingAutomaticMatches() async throws {
        let source = "alpha ALPHA beta a.b 中文👋\nnext line"
        try await withEditor(source) { editor, find in
            let window = try XCTUnwrap(editor.window)
            let text = source as NSString
            find.query = "ALPHA"
            try await settle { find.total == 2 }
            XCTAssertTrue(window.makeFirstResponder(editor))
            find.present()
            XCTAssertEqual(find.query, "ALPHA", "An automatic match must not replace the query")
            editor.setSelectedRange(text.range(of: "beta"))
            find.present()
            XCTAssertEqual(find.query, "beta")
            try await settle { find.total == 1 }
            find.present(replacing: true)
            find.options.regex = true
            try await settle { find.total == 1 }
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(text.range(of: "a.b"))
            find.present()
            XCTAssertEqual(find.query, NSRegularExpression.escapedPattern(for: "a.b"))
            XCTAssertTrue(find.showsReplace)
            try await settle { find.total == 1 }
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(text.range(of: "中文👋"))
            find.present()
            XCTAssertEqual(find.query, "中文👋")
            try await settle { find.total == 1 }
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            find.present()
            XCTAssertEqual(find.query, "中文👋")
            editor.setSelectedRange(text.range(of: "👋\nnext"))
            find.present()
            XCTAssertEqual(find.query, "中文👋", "Multiline selections do not seed the single-line input")
            let other = NSTextField(string: "")
            window.contentView?.addSubview(other)
            defer { other.removeFromSuperview() }
            XCTAssertTrue(window.makeFirstResponder(other))
            editor.setSelectedRange(text.range(of: "beta"))
            find.present()
            XCTAssertEqual(find.query, "中文👋", "A retained source selection must not override the input field")
            XCTAssertEqual(editor.string, source)
        }
    }

    func testFindWidgetFitsBothRowsAcrossNarrowAndWidePanes() async throws {
        try await withEditor("alpha ALPHA alpha\n") { editor, find in
            let window = try XCTUnwrap(editor.window)
            let host = try XCTUnwrap(window.contentView)
            find.query = "alpha"
            try await settle { find.total == 3 }
            find.present(replacing: true)
            let pid = ProcessInfo.processInfo.processIdentifier
            let access = await Task.detached {
                var windows: CFTypeRef?
                return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString,
                                                      &windows).rawValue
            }.value
            XCTAssertEqual(access, AXError.success.rawValue)
            @MainActor func attribute(_ node: NSObject, _ name: String) -> Any? {
                guard node.responds(to: NSSelectorFromString(name)) else { return nil }
                return node.value(forKey: name)
            }
            @MainActor func elements(_ node: NSObject) -> [NSObject] {
                let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                    ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
                return [node] + children.flatMap(elements)
            }
            @MainActor func controls() -> [String: CGRect] {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var result: [String: CGRect] = [:]
                for node in (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(elements) {
                    guard let id = attribute(node, "accessibilityIdentifier") as? String,
                          id.hasPrefix("bailey.find."),
                          let value = attribute(node, "accessibilityFrame") as? NSValue else { continue }
                    result[id] = window.convertFromScreen(value.rectValue)
                }
                return result
            }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                for width in [150.0, 210, 246, 290, 326, 360, 600, 900] {
                    window.setContentSize(.init(width: width, height: 340))
                    try await settle {
                        abs(host.bounds.width - width) < 1 &&
                            controls()["bailey.find.replacement"] != nil
                    }
                    // Wait for the SwiftUI geometry update after changing the host size.
                    try await Task.sleep(for: .milliseconds(30))
                    let frames = controls()
                    let query = try XCTUnwrap(frames["bailey.find.query"])
                    let replacement = try XCTUnwrap(frames["bailey.find.replacement"])
                    let close = try XCTUnwrap(frames["bailey.find.close"])
                    let toggle = try XCTUnwrap(frames["bailey.find.replace-toggle"])
                    XCTAssertGreaterThan(query.width, 12, "width=\(width)")
                    XCTAssertGreaterThan(replacement.width, 12, "width=\(width)")
                    XCTAssertEqual(query.minX, replacement.minX, accuracy: 2)
                    XCTAssertLessThanOrEqual(close.maxX - toggle.minX, 355)
                    XCTAssertLessThanOrEqual(close.maxX, host.bounds.maxX + 1)
                    XCTAssertGreaterThanOrEqual(toggle.minX, -1)
                    for (id, frame) in frames {
                        XCTAssertGreaterThanOrEqual(frame.minX, -1, id)
                        XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX + 1, id)
                    }
                    let ids = ["replace-toggle", "query", "case", "word", "regex", "count",
                               "previous", "next", "selection", "close"]
                    let firstRow = ids.compactMap { frames["bailey.find." + $0] }
                    for (left, right) in zip(firstRow, firstRow.dropFirst()) {
                        XCTAssertLessThanOrEqual(left.maxX, right.minX + 1, "width=\(width)")
                    }
                    if width >= 360 {
                        for id in ids + ["preserve-case", "replace", "replace-all"] {
                            XCTAssertNotNil(frames["bailey.find." + id], "Missing \(id) at \(width)pt")
                        }
                    }
                }
            }
            XCTAssertEqual(editor.string, "alpha ALPHA alpha\n")
        }
    }

    func testCompressedIndexPreservesVariableAndZeroWidthRangesAcrossPages() throws {
        var index = TextFindMatchIndex()
        var expected: [NSRange] = []
        var end = 0
        for i in 0..<8_193 {
            let gap = i.isMultiple(of: 31) ? 16_385 : i % 7
            let length = i.isMultiple(of: 23) ? 129 : i % 5
            let match = NSRange(location: end + gap, length: length)
            index.append(match)
            expected.append(match)
            end = NSMaxRange(match)
        }
        XCTAssertEqual(index.count, expected.count)
        for i in expected.indices {
            XCTAssertEqual(index.range(at: i), expected[i])
        }
        XCTAssertNil(index.range(at: -1))
        XCTAssertNil(index.range(at: expected.count))
        for i in stride(from: 0, to: expected.count, by: 7) {
            let position = expected[i].location
            XCTAssertEqual(index.lowerBound(position), expected.firstIndex { $0.location >= position })
            let viewport = NSRange(location: max(0, position - 3), length: 100)
            let actual = Array(index.intersecting(viewport))
            let wanted = expected.filter {
                $0.location < NSMaxRange(viewport) &&
                    ($0.location >= viewport.location || NSMaxRange($0) > viewport.location)
            }
            XCTAssertEqual(actual, wanted)
            let otherHits = expected.enumerated().compactMap { offset, match -> NSRange? in
                guard offset != i, match.location < NSMaxRange(viewport),
                      match.location >= viewport.location || NSMaxRange(match) > viewport.location else { return nil }
                return match
            }
            let endpoints = otherHits.first.flatMap { first in
                otherHits.last.map { first.location...($0.location + max(0, $0.length - 1)) }
            }
            XCTAssertEqual(index.overviewHitEndpoints(in: viewport, excluding: i), endpoints)
        }
        XCTAssertLessThan(index.storageBytes, expected.count * MemoryLayout<NSRange>.stride / 4)
    }

    func testQueuedFindUsesTheNewestNativeTextAndDoesNotKeepUndoneMatches() async throws {
        let source = String(repeating: "alpha beta\n", count: 40_002)
        let appended = "临时结果👩‍🚀\n"
        try await withEditor(source) { editor, find in
            var options = TextFindOptions()
            options.regex = true
            find.options = options
            find.query = "alpha|\\p{L}+beta"
            try await Task.sleep(for: .milliseconds(3))
            editor.insertText(appended, replacementRange: NSRange(location: source.utf16.count, length: 0))
            editor.breakUndoCoalescing()
            find.query = "临时结果👩‍🚀"
            try await settle { find.total == 1 }
            let range = NSRange(location: source.utf16.count,
                                length: ("临时结果👩‍🚀" as NSString).length)
            XCTAssertEqual(find.currentMatch, range)
            XCTAssertEqual(Array(find.visibleMatches(in: range)), [range])
            XCTAssertEqual(Data(editor.string.utf8), Data((source + appended).utf8))
            let undo = try XCTUnwrap(editor.undoManager)
            undo.undo()
            try await settle { find.total == 0 }
            XCTAssertNil(find.currentMatch)
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
        }
    }

    func testHeavySupersededRegexYieldsToTheLatestQuery() async throws {
        let source = String(repeating: "a", count: 40_000) + "\nfinal-marker\n"
        try await withEditor(source) { editor, find in
            var options = TextFindOptions()
            options.regex = true
            find.options = options
            find.query = "(a+)+Z"
            try await Task.sleep(for: .milliseconds(7))
            let start = ContinuousClock.now
            find.query = "final-marker"
            try await settle { find.total == 1 }
            XCTAssertLessThan(start.duration(to: .now), .seconds(3),
                              "Cancellation must not make the latest query wait for an expensive old regex")
            let marker = (source as NSString).range(of: "final-marker")
            XCTAssertFalse(find.invalidPattern)
            XCTAssertEqual(find.currentMatch, marker)
            XCTAssertEqual(Array(find.visibleMatches(in: marker)), [marker])
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
        }
    }

    func testRegularAndVariableFindPagesShareExactViewportAndNavigationCoordinates() {
        var index = TextFindMatchIndex()
        var expected: [NSRange] = []
        var end = 0
        for position in 0..<1_803 {
            let gap: Int, length: Int
            switch position / 256 {
            case 0, 1, 6: (gap, length) = (1, 2)
            case 3, 4: (gap, length) = (2, 0)
            default: (gap, length) = (position % 5 == 0 ? 128 : 4, position % 6)
            }
            let range = NSRange(location: end + gap, length: length)
            index.append(range)
            expected.append(range)
            end = NSMaxRange(range)
        }
        for position in expected.indices {
            XCTAssertEqual(index.range(at: position), expected[position])
        }
        for boundary in stride(from: 256, to: expected.count, by: 256) {
            for selected in (boundary - 2) ... min(boundary + 2, expected.count - 1) {
                let location = expected[selected].location
                XCTAssertEqual(index.lowerBound(location), selected)
                let clip = NSRange(location: max(0, location - 2), length: 16)
                let visible = expected.filter { range in
                    range.location < NSMaxRange(clip) &&
                        (range.location >= clip.location || NSMaxRange(range) > clip.location)
                }
                XCTAssertEqual(Array(index.intersecting(clip)), visible)
                let remaining = visible.filter { $0 != expected[selected] }
                let endpoints = remaining.first.flatMap { first in
                    remaining.last.map { first.location...($0.location + max(0, $0.length - 1)) }
                }
                XCTAssertEqual(index.overviewHitEndpoints(in: clip, excluding: selected), endpoints)
            }
        }
        XCTAssertLessThan(index.storageBytes, expected.count)

        var zeroWidth = TextFindMatchIndex()
        let empty = NSRange(location: 0, length: 0)
        let viewport = NSRange(location: 0, length: 1)
        for _ in 0..<256 { zeroWidth.append(empty) }
        let snapshot = zeroWidth.intersecting(viewport)
        for _ in 0..<257 { zeroWidth.append(empty) }
        XCTAssertEqual(Array(snapshot), Array(repeating: empty, count: 256),
                       "Compact the builder without changing an existing viewport iterator.")
        XCTAssertEqual(Array(zeroWidth.intersecting(viewport)), Array(repeating: empty, count: 513))
        XCTAssertEqual(zeroWidth.lowerBound(0), 0)
        XCTAssertEqual(zeroWidth.lowerBound(1), 513)
        XCTAssertEqual(zeroWidth.overviewHitEndpoints(in: viewport, excluding: 256), 0...0)
    }

    func testDenseIndexAtMaximumTextCapacity() {
        let capacity = FileTab.maxTextBytes
        var index = TextFindMatchIndex()
        let started = ContinuousClock.now
        for location in 0..<capacity { index.append(NSRange(location: location, length: 1)) }
        XCTAssertEqual(index.count, capacity)
        XCTAssertEqual(index.range(at: capacity - 1), NSRange(location: capacity - 1, length: 1))
        for step in 0..<100 {
            let position = capacity * step / 100
            XCTAssertEqual(index.lowerBound(position), position)
            XCTAssertEqual(index.range(at: position), NSRange(location: position, length: 1))
        }
        let everyHit = NSRange(location: 0, length: capacity)
        XCTAssertEqual(index.overviewHitEndpoints(in: everyHit, excluding: 0), 1...(capacity - 1))
        XCTAssertEqual(index.overviewHitEndpoints(in: everyHit, excluding: capacity - 1), 0...(capacity - 2))
        XCTAssertLessThan(index.storageBytes, capacity / 8)
        print("FIND_DENSE_INDEX count=\(index.count) bytes=\(index.storageBytes) elapsed=\(started.duration(to: .now))")
    }

    func testLongSingleLiteralSearchPreservesScopeCaseAndICUFallback() async throws {
        let source = String(repeating: "a A .\n", count: 4_096)
        try await withEditor(source) { editor, find in
            find.query = "a"
            try await settle { find.total == 8_192 }
            let selection = NSRange(location: 6_000, length: 12_000)
            editor.setSelectedRange(selection)
            try await settle { find.selectionCandidate == selection }
            find.toggleSelectionScope()
            try await settle { find.total == 4_000 }
            XCTAssertEqual(find.scope, selection)
            find.options.matchCase = true
            try await settle { find.total == 2_000 }
            XCTAssertEqual(Array(find.visibleMatches(in: NSRange(location: 5_999, length: 6))),
                           [NSRange(location: 6_000, length: 1)])
            find.toggleSelectionScope()
            try await settle { find.total == 4_096 }
            find.query = "."
            try await settle { find.total == 4_096 && find.currentMatch?.location.isMultiple(of: 6) == false }
            find.options.regex = true
            try await settle { find.total == 20_480 }
            XCTAssertEqual(editor.string, source)
        }

        let mixed = String(repeating: "xxxx x\n", count: 2_500) + "k K K"
        let kelvin = (mixed as NSString).range(of: "K", options: .literal)
        try await withEditor(mixed) { editor, find in
            find.query = "k"
            try await settle { find.total == 3 }
            XCTAssertEqual(Array(find.visibleMatches(in: kelvin)), [kelvin])
            find.options.matchCase = true
            try await settle { find.total == 1 }
            XCTAssertTrue(find.visibleMatches(in: kelvin).isEmpty)
            XCTAssertTrue(editor.string.utf8.elementsEqual(mixed.utf8))
        }
    }

    func testASCIIReplaceAllKeepsExactBytesAndOneNativeUndo() async throws {
        let prefix = "opening\r\n"
        let first = String(repeating: "aA", count: 4_275)
        let gap = "\r\nmid-line\r\n"
        let second = String(repeating: "A", count: 8_433)
        let suffix = "\r\nuntouched"
        let source = prefix + first + gap + second + suffix
        try await withEditor(source) { editor, find in
            find.query = "a"
            let total = first.utf16.count + second.utf16.count
            try await settle { find.total == total }
            find.present(replacing: true)
            let literal = "🧪e\u{301}$1"
            find.replacement = literal
            let expected = prefix + String(repeating: literal, count: first.utf16.count) + gap
                + String(repeating: literal, count: second.utf16.count) + suffix
            find.replace(all: true)
            try await settle { editor.string.utf8.elementsEqual(expected.utf8) }
            let undo = try XCTUnwrap(editor.undoManager)
            undo.undo()
            XCTAssertTrue(editor.string.utf8.elementsEqual(source.utf8))
            undo.redo()
            XCTAssertTrue(editor.string.utf8.elementsEqual(expected.utf8))
            undo.undo()
            try await settle { find.total == total }

            find.replacement = ""
            find.replace(all: true)
            try await settle { editor.string.utf8.elementsEqual((prefix + gap + suffix).utf8) }
            undo.undo()
            XCTAssertTrue(editor.string.utf8.elementsEqual(source.utf8))
        }
    }

    func testDenseMatchesRemainHighlightedAndNavigateBeyondTheOldCacheLimit() async throws {
        let count = 40_001
        let source = String(repeating: "a x\n", count: count)
        try await withEditor(source) { editor, find in
            find.query = "a"
            try await settle { find.total == count }
            let tail = NSRange(location: (count - 1) * 4, length: 1)
            XCTAssertEqual(Array(find.visibleMatches(in: tail)), [tail])
            editor.setSelectedRange(tail)
            find.navigate(forward: true)
            try await settle { find.current == 0 }
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 1))
            find.navigate(forward: false)
            try await settle { find.current == count - 1 }
            XCTAssertEqual(editor.selectedRange(), tail)
            XCTAssertEqual(Array(find.visibleMatches(in: tail)), [tail])
            find.dismiss()
            XCTAssertTrue(find.visibleMatches(in: tail).isEmpty)
            XCTAssertEqual(editor.string, source)
        }
    }

    private func renderedMatch(_ range: NSRange, editor: NativeCodeTextView) throws -> Data {
        try XCTUnwrap(Self.renderedMatchBitmap(range, editor: editor).tiffRepresentation)
    }

    private static func renderedMatchBitmap(_ range: NSRange, editor: NativeCodeTextView) throws -> NSBitmapImageRep {
        try FindGlyphPixels.bitmap(for: range, in: editor, on: XCTUnwrap(editor.enclosingScrollView))
    }

    func testFindFillsAreYellowAndOrangeAndPreserveNativeSelection() async throws {
        let source = "needle, then needle; keep selection\n"
        let text = source as NSString
        let first = text.range(of: "needle")
        let second = text.range(of: "needle", options: .backwards)
        let selection = text.range(of: "keep selection")
        let caret = NSRange(location: text.length, length: 0)
        let savedThemes = (Theme.terminal(dark: false).name, Theme.terminal(dark: true).name)
        Theme.reloadSelection(light: Theme.defaultLightThemeName, dark: Theme.defaultDarkThemeName)
        defer { Theme.reloadSelection(light: savedThemes.0, dark: savedThemes.1) }
        try await withEditor(source) { editor, find in
            let window = try XCTUnwrap(editor.window)
            editor.highlightSelectedLine = false
            for appearance: NSAppearance.Name in [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
            ] {
                window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
                @MainActor func capture(_ range: NSRange) throws -> FindGlyphPixels {
                    editor.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    return try FindGlyphPixels(TextFindTests.renderedMatchBitmap(range, editor: editor))
                }
                editor.setSelectedRange(caret)
                let beforeFirst = try capture(first)
                let beforeSecond = try capture(second)
                editor.setSelectedRange(selection)
                let beforeSelection = try capture(selection)
                editor.setSelectedRange(first)
                let beforeOverlap = try capture(first)
                editor.setSelectedRange(caret)
                find.query = "needle"
                try await settle { find.total == 2 }
                XCTAssertEqual(find.current, 0, appearance.rawValue)
                XCTAssertEqual(editor.selectedRange(), first, "Find still selects a real result for editing and copy")

                let scroll = try XCTUnwrap(editor.enclosingScrollView)
                let bounds = scroll.bounds
                let rect = CGRect(x: bounds.minX, y: scroll.isFlipped ? bounds.minY : bounds.maxY - 68,
                                  width: min(520, bounds.width), height: 68)
                for overlapping in [true, false] {
                    editor.setSelectedRange(overlapping ? first : caret)
                    window.displayIfNeeded()
                    if appearance == .aqua || appearance == .darkAqua {
                        let bitmap = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in: rect))
                        scroll.cacheDisplay(in: rect, to: bitmap)
                        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                        let theme = appearance == .aqua ? "light" : "dark"
                        attachment.name = "Find-fills-\(theme)" + (overlapping ? "-selection" : "")
                        attachment.lifetime = .keepAlways
                        add(attachment)
                    }
                    if overlapping {
                        let selectedHit = try capture(first)
                        XCTAssertGreaterThan(try selectedHit.changedInterior(comparedTo: beforeOverlap), 0.12,
                                             "The colored current match remains visible above the real selection")
                        XCTAssertGreaterThan(selectedHit.interiorContrast, 4.5)
                        print("FIND_FILL_OVERLAP \(appearance.rawValue) selected=\(selectedHit.backgroundRGB) contrast=\(selectedHit.interiorContrast); "
                            + "native=\(beforeOverlap.backgroundRGB) nativeContrast=\(beforeOverlap.interiorContrast) "
                            + "appearance=\(editor.effectiveAppearance.name.rawValue) key=\(window.isKeyWindow)")
                    }
                }
                let active = try capture(first)
                let other = try capture(second)
                let current = active.backgroundRGB, ordinary = other.backgroundRGB
                print("FIND_FILLS \(appearance.rawValue) current=\(current) ordinary=\(ordinary) "
                    + "contrast=\(active.interiorContrast)/\(other.interiorContrast)")
                XCTAssertGreaterThan(try active.changedInterior(comparedTo: beforeFirst), 0.28)
                XCTAssertGreaterThan(try other.changedInterior(comparedTo: beforeSecond), 0.28)
                XCTAssertGreaterThan(current[0] - current[1], ordinary[0] - ordinary[1] + 12,
                                     "The current continuous fill must look clearly more orange")
                XCTAssertGreaterThan(ordinary[1] - ordinary[2], 16, "Other occurrences retain a real yellow fill")
                XCTAssertGreaterThan(active.interiorContrast, 4.5)
                XCTAssertGreaterThan(other.interiorContrast, 4.5)
                editor.setSelectedRange(first)
                let overlap = try capture(first)
                XCTAssertGreaterThan(zip(overlap.backgroundRGB, current).map { abs($0.0 - $0.1) }.max() ?? 0, 9,
                                     "A match with selection must be visibly different from the same match without selection")
                editor.setSelectedRange(selection)
                XCTAssertEqual(try capture(selection).changedInterior(comparedTo: beforeSelection), 0)
                XCTAssertEqual(editor.selectedRange(), selection)
                find.query = ""
                XCTAssertEqual(try capture(first).changedInterior(comparedTo: beforeFirst), 0)
                XCTAssertEqual(try capture(second).changedInterior(comparedTo: beforeSecond), 0)
                XCTAssertEqual(editor.string, source)
            }
            find.dismiss()
        }
    }

    func testFindFillContrastAcrossBundledThemes() throws {
        func contrast(_ first: NSColor, _ second: NSColor) throws -> CGFloat {
            func light(_ color: NSColor) throws -> CGFloat {
                let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
                return FindGlyphPixels.luminance([rgb.redComponent, rgb.greenComponent, rgb.blueComponent])
            }
            let a = try light(first)
            let b = try light(second)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        let themes = Theme.commonDarkThemes + Theme.commonLightThemes
        XCTAssertEqual(themes.count, 60)
        var minimum = CGFloat.infinity
        for theme in themes {
            let canvas = theme.backgroundNSColor
            let text = theme.foregroundNSColor
            let original = try contrast(canvas, text)
            for overText in [false, true] {
                for increased in [false, true] {
                    let style = FindMatchStyle(background: canvas, foreground: text, increasedContrast: increased,
                                               overText: overText)
                    for tint in [style.ordinary, style.current] {
                        let hue = tint.withAlphaComponent(1)
                        let background = overText ? canvas.blended(withFraction: tint.alphaComponent, of: hue) ?? canvas : tint
                        let ink = overText ? text.blended(withFraction: tint.alphaComponent, of: hue) ?? text : text
                        let measured = try contrast(background, ink)
                        minimum = min(measured, minimum)
                        let standard: CGFloat = overText ? 6 : 4.5
                        XCTAssertGreaterThanOrEqual(measured, min(standard + (increased ? 1 : 0), original * 0.9) - 0.01,
                                                    "\(theme.name), overText: \(overText), increased: \(increased)")
                        XCTAssertGreaterThan(tint.alphaComponent, 0)
                    }
                }
            }
        }
        print("FIND_FILL_CONTRAST 60 themes min=\(minimum)")
    }


    func testAdjacentAndZeroWidthFindFillsFollowOnlyTheCurrentMatch() async throws {
        let source = "aaaa\nxZ xZ\n"
        let value = source as NSString
        try await withEditor(source) { editor, find in
            let window = try XCTUnwrap(editor.window)
            window.appearance = try XCTUnwrap(NSAppearance(named: .aqua))
            editor.highlightSelectedLine = false
            let parking = NSRange(location: value.length, length: 0)
            let letters = (0..<4).map { NSRange(location: $0, length: 1) }
            @MainActor func samples(at step: Int) throws -> [Double] {
                let prior = editor.selectedRange()
                editor.setSelectedRange(parking)
                defer { editor.setSelectedRange(prior) }
                window.displayIfNeeded()
                if step == 0 {
                    let scroll = try XCTUnwrap(editor.enclosingScrollView)
                    let rect = CGRect(x: 0, y: scroll.isFlipped ? 0 : scroll.bounds.height - 65, width: 170, height: 65)
                    let bitmap = try FindGlyphPixels.bitmap(rect, on: scroll)
                    let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                                   uniformTypeIdentifier: "public.png")
                    attachment.name = "Find-fills-adjacent-current"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                return try letters.map { range in
                    let glyph = try FindGlyphPixels(Self.renderedMatchBitmap(range, editor: editor))
                    let orange = (0..<glyph.height).reduce(0) { count, y in
                        count + (0..<glyph.width).count { x in
                            let rgb = glyph.rgb(x: x, y: y)
                            return rgb[0] - rgb[1] > 34 && rgb[0] - rgb[2] > 42
                        }
                    }
                    return Double(orange) / Double(glyph.width * glyph.height)
                }
            }
            editor.setSelectedRange(parking)
            find.query = "a"
            try await settle { find.total == 4 }
            @MainActor func assertCurrent(_ expected: Int, line: UInt = #line) throws {
                XCTAssertEqual(find.current, expected, line: line)
                let fills = try samples(at: expected)
                print("FIND_ADJACENT current=\(expected) orangePixels=\(fills)")
                for (index, fill) in fills.enumerated() {
                    if index == expected {
                        XCTAssertGreaterThan(fill, 0.25, line: line)
                    } else {
                        XCTAssertLessThan(fill, 0.08, line: line)
                    }
                }
            }
            try assertCurrent(0)
            find.navigate(forward: true)
            try assertCurrent(1)
            find.navigate(forward: false)
            try assertCurrent(0)
            find.navigate(forward: false)
            try assertCurrent(3)

            find.query = ""
            editor.setSelectedRange(parking)
            let zeroes = [value.range(of: "Z").location, value.range(of: "Z", options: .backwards).location]
                .map { NSRange(location: $0, length: 0) }
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            @MainActor func insertionPixels(_ range: NSRange) throws -> FindGlyphPixels {
                let prior = editor.selectedRange()
                editor.setSelectedRange(parking)
                defer { editor.setSelectedRange(prior) }
                window.displayIfNeeded()
                let onscreen = editor.firstRect(forCharacterRange: range, actualRange: nil)
                let caret = scroll.convert(window.convertFromScreen(onscreen), from: nil)
                let area = CGRect(x: caret.midX - 2, y: caret.minY, width: 4, height: caret.height)
                return try FindGlyphPixels(FindGlyphPixels.bitmap(area, on: scroll))
            }
            let clear = try zeroes.map { try insertionPixels($0) }
            find.options.regex = true
            find.query = "(?=Z)"
            try await settle { find.total == 2 }
            XCTAssertEqual(find.currentMatch, zeroes[0])
            XCTAssertGreaterThan(try insertionPixels(zeroes[0]).changedInterior(comparedTo: clear[0]), 0.5)
            XCTAssertEqual(try insertionPixels(zeroes[1]).changedInterior(comparedTo: clear[1]), 0)
            find.navigate(forward: true)
            XCTAssertEqual(find.currentMatch, zeroes[1])
            XCTAssertEqual(try insertionPixels(zeroes[0]).changedInterior(comparedTo: clear[0]), 0)
            XCTAssertGreaterThan(try insertionPixels(zeroes[1]).changedInterior(comparedTo: clear[1]), 0.5)
            find.dismiss()
            XCTAssertEqual(try insertionPixels(zeroes[1]).changedInterior(comparedTo: clear[1]), 0)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testDenseLongLineFindPaintsWithoutReflowOrExhaustingTheViewport() async throws {
        let settings = AppSettings.shared
        let previousWrap = settings.editorWrapMode
        let previousWidth = settings.longLineDisplayWidth
        settings.editorWrapMode = .off
        settings.longLineDisplayWidth = .standard
        defer {
            settings.editorWrapMode = previousWrap
            settings.longLineDisplayWidth = previousWidth
        }
        let source = String(repeating: "a ", count: 40_001) + "\n"
        try await withEditor(source) { editor, find in
            editor.highlightSelectedLine = false
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            let geometry = scroll.contentView.bounds.size
            let match = NSRange(location: 40, length: 1)
            let before = try renderedMatch(match, editor: editor)
            find.query = "a"
            try await settle { find.total == 40_001 }
            let bitmap = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds))
            let start = ContinuousClock.now
            scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
            let elapsed = start.duration(to: .now)
            print("FIND_DENSE_LONG_LINE matches=40001 draw=\(elapsed)")
            XCTAssertLessThan(elapsed, .milliseconds(250))
            XCTAssertNotEqual(try renderedMatch(match, editor: editor), before,
                              "Faster rendering must retain actual unselected match pixels")
            XCTAssertEqual(scroll.contentView.bounds.size, geometry)
            XCTAssertEqual(editor.string, source)
            let tail = NSRange(location: 80_000, length: 1)
            XCTAssertEqual(Array(find.visibleMatches(in: tail)), [tail])
            find.dismiss()
            XCTAssertEqual(try renderedMatch(match, editor: editor), before)
        }
    }

    func testLongBidirectionalLineHighlightsAfterHorizontalScroll() async throws {
        let settings = AppSettings.shared
        let previousWrap = settings.editorWrapMode
        let previousWidth = settings.longLineDisplayWidth
        settings.editorWrapMode = .off
        settings.longLineDisplayWidth = .standard
        defer {
            settings.editorWrapMode = previousWrap
            settings.longLineDisplayWidth = previousWidth
        }
        let unit = "a אבג 漢字 "
        let source = String(repeating: unit, count: 5_001) + "\n"
        try await withEditor(source) { editor, find in
            editor.highlightSelectedLine = false
            let target = NSRange(location: unit.utf16.count * 100 + 2, length: 3)
            editor.scrollRangeToVisible(target)
            editor.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
            let before = try renderedMatch(target, editor: editor)
            find.query = "אבג"
            try await settle { find.total == 5_001 }
            editor.scrollRangeToVisible(target)
            editor.layoutSubtreeIfNeeded()
            XCTAssertNotEqual(try renderedMatch(target, editor: editor), before,
                              "Visible RTL glyphs must be highlighted after horizontal scrolling")
            find.dismiss()
            XCTAssertEqual(try renderedMatch(target, editor: editor), before)
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
        }
    }

    func testCanceledReplaceAndReadOnlySurfaceNeverMutateTheDocument() async throws {
        let source = String(repeating: "alpha 中文👋\r\n", count: 30_000)
        try await withEditor(source) { editor, find in
            find.query = "alpha"
            try await settle { find.total == 30_000 }
            find.present(replacing: true)
            find.replacement = "beta"
            find.replace(all: true)
            find.query = "不存在"
            try await settle { find.total == 0 }
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
            find.query = "alpha"
            try await settle { find.total == 30_000 }
            find.replace(all: true)
            find.dismiss()
            find.present()
            find.query = "不存在"
            try await settle { find.total == 0 }
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
            editor.isEditable = false
            find.query = "alpha"
            try await settle { find.total == 30_000 }
            find.replace(all: true)
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
        }
    }

    func testZeroWidthRegexAndUnicodeWholeWordSearchAndReplace() async throws {
        let source = "a\r\na\n汉字 汉字甲 _汉字 汉字_ 👋\n"
        try await withEditor(source) { editor, find in
            find.options.regex = true
            find.query = "(?=a)"
            try await settle { find.total == 2 }
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
            find.navigate(forward: true)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
            find.navigate(forward: true)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
            find.present(replacing: true)
            find.replacement = "X"
            find.replace(all: true)
            let expected = "Xa\r\nXa\n汉字 汉字甲 _汉字 汉字_ 👋\n"
            try await settle { editor.string.utf8.elementsEqual(expected.utf8) }
            editor.undoManager?.undo()
            XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
            find.options.regex = false
            find.options.wholeWord = true
            find.query = "汉字"
            try await settle { find.total == 1 }
            XCTAssertEqual(editor.selectedRange(), (source as NSString).range(of: "汉字"))
        }
    }

    func testSupersededQueriesAndClosedDocumentCannotPublishOldMatches() async throws {
        let source = String(repeating: "alpha 中文👋\r\n", count: 30_000) + "unique"
        try await withEditor(source) { editor, find in
            find.query = "alpha"
            find.options.regex = true
            find.query = "("
            find.query = "unique"
            try await settle { find.total == 1 }
            XCTAssertFalse(find.invalidPattern)
            XCTAssertEqual(editor.selectedRange(), (source as NSString).range(of: "unique"))
            find.query = "."
            find.dismiss()
            XCTAssertNil(find.total)
            XCTAssertTrue(find.visibleMatches(in: NSRange(location: 0, length: 100)).isEmpty)
            find.present()
            find.query = "不存在"
            try await settle { find.total == 0 }
            XCTAssertFalse(find.invalidPattern)
            find.query = "("
            try await settle { find.invalidPattern }
            XCTAssertEqual(find.total, 0)
            find.detach(from: editor)
            XCTAssertNil(find.total)
            XCTAssertNil(editor.findOwner)
        }
    }
}

@MainActor
struct FindGlyphPixels {
    let width: Int
    let height: Int
    private let rowBytes: Int
    private let bytes: [UInt8]

    init(_ bitmap: NSBitmapImageRep) throws {
        let image = try XCTUnwrap(bitmap.cgImage)
        width = image.width
        height = image.height
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let buffer = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        rowBytes = context.bytesPerRow
        bytes = Array(UnsafeBufferPointer(start: buffer, count: rowBytes * height))
    }

    func rgb(x: Int, y: Int) -> [Int] {
        let offset = y * rowBytes + x * 4
        return (0..<3).map { Int(bytes[offset + $0]) }
    }

    static func bitmap(for range: NSRange, in editor: NativeCodeTextView, on surface: NSView) throws -> NSBitmapImageRep {
        let layout = editor.nativeLayoutManager
        let manager = editor.nativeContentManager
        let textRange = try XCTUnwrap(NSTextRange(range, in: manager))
        var frame: NSRect = .null
        layout.enumerateTextSegments(in: textRange, type: .standard, options: .rangeNotRequired) { _, rect, _, _ in
            frame = frame.union(rect.offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y))
            return true
        }
        return try bitmap(surface.convert(frame.intersection(editor.visibleRect), from: editor), on: surface)
    }

    static func bitmap(_ box: NSRect, on surface: NSView) throws -> NSBitmapImageRep {
        XCTAssertFalse(box.isEmpty, "The test match must be rendered in the actual viewport")
        let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: box))
        surface.cacheDisplay(in: box, to: bitmap)
        return bitmap
    }

    private var interiorX: Range<Int> { (width / 8)..<(width * 7 / 8) }
    private var interiorY: Range<Int> { (height / 3)..<(height * 2 / 3) }

    func contrast(in pixels: CGRect) throws -> CGFloat {
        let box = pixels.insetBy(dx: 2, dy: 2).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        XCTAssertGreaterThan(box.width, 7)
        XCTAssertGreaterThan(box.height, 7)
        guard !box.isNull, !box.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        var histogram: [[Int]: Int] = [:]
        for y in Int(box.minY)..<Int(box.maxY) {
            for x in Int(box.minX)..<Int(box.maxX) { histogram[rgb(x: x, y: y), default: 0] += 1 }
        }
        let background = try XCTUnwrap(histogram.max(by: { $0.value < $1.value })?.key)
        let paper = Self.luminance(background.map { CGFloat($0) / 255 })
        let samples = histogram.map { (rgb, count) in
            let ink = Self.luminance(rgb.map { CGFloat($0) / 255 })
            return (ratio: (max(ink, paper) + 0.05) / (min(ink, paper) + 0.05), count: count)
        }.sorted { $0.ratio > $1.ratio }
        var count = 0
        for sample in samples {
            count += sample.count
            if count >= Int(box.width * box.height) / 10 { return sample.ratio }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    func changedInterior(comparedTo reference: Self, minimumChannelDifference: Int = 32) throws -> CGFloat {
        try checkDimensions(reference)
        let count = interiorY.reduce(0) { sum, y in
            sum + interiorX.count { x in
                zip(rgb(x: x, y: y), reference.rgb(x: x, y: y)).contains {
                    abs($0.0 - $0.1) >= minimumChannelDifference
                }
            }
        }
        return CGFloat(count) / CGFloat(interiorX.count * interiorY.count)
    }

    var backgroundRGB: [Int] {
        var histogram: [[Int]: Int] = [:]
        for y in interiorY {
            for x in interiorX { histogram[rgb(x: x, y: y), default: 0] += 1 }
        }
        return histogram.max(by: { $0.value < $1.value })?.key ?? [0, 0, 0]
    }

    var interiorContrast: CGFloat {
        let levels = interiorY.flatMap { y in
            interiorX.map { x in Self.luminance(rgb(x: x, y: y).map { CGFloat($0) / 255 }) }
        }.sorted()
        return (levels[levels.count * 9 / 10] + 0.05) / (levels[levels.count / 10] + 0.05)
    }

    static func luminance(_ rgb: [CGFloat]) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb[0]) + 0.7152 * linear(rgb[1]) + 0.0722 * linear(rgb[2])
    }

    private func checkDimensions(_ reference: Self) throws {
        _ = try XCTUnwrap(width == reference.width && height == reference.height && height > 6 ? true : nil,
                         "The actual glyph frame must be unchanged by search: \(width)x\(height) vs. \(reference.width)x\(reference.height)")
    }
}

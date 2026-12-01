import AppKit
import SwiftUI
import TreeSitterClient
import XCTest
@testable import Bailey

@MainActor
final class SyntaxViewportQueryTests: XCTestCase {
    func testRestoredRealFileQueriesVisibleGlyphsBeforeAnyOffscreenPrefix() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bailey-visible-source-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "fixture.swift")
        let source = (0..<900).map { "func sample\($0)() { let value = \"中文👋\" }\r\n" }.joined()
        try Data(source.utf8).write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        file.editorState.scrollY = 7_500
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false, canFocus: { false }))
        let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 820, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        let stop = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            host.layoutSubtreeIfNeeded()
            if let scroll = file.editorView as? NSScrollView, scroll.contentView.bounds.origin.y > 1_000,
               let editor = scroll.documentView as? NativeCodeTextView, let syntax = editor.syntaxCoordinator {
                let actual = editor.syntaxVisibleRanges()
                if let first = actual.first, first > 1_024, !syntax.valid.isEmpty, actual.isSubset(of: syntax.valid) {
                    XCTAssertEqual(syntax.valid, actual, "First finished coverage is actual visible native glyphs only")
                    XCTAssertFalse(syntax.valid.contains(first - 1))
                    let nativeString = try XCTUnwrap(editor.textStorage?.string)
                    XCTAssertEqual(Data(nativeString.utf8), Data(source.utf8))
                    print("P2_VIEWPORT_FIRST source_units=\(source.utf16.count) glyphs_first=\(first) query_coverage=\(actual.count) intervals=\(actual.rangeView.count)")
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(3))
        } while ContinuousClock.now < stop
        XCTFail("Autonomous native layout did not publish the restored visible viewport")
    }

    func testRealSourceFarJumpsHorizontalResizeAndBackgroundReturn() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bailey-source-geometry-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = (0..<840).map { index in
            "let token\(index) = \(index) // " + (index % 4 == 0 ? String(repeating: "x", count: 790) : "中文👋")
                + "\r\n"
        }.joined()
        let bytes = Data(source.utf8)
        let path = folder.appending(path: "wide.swift")
        try bytes.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        func sourceView(size: CGFloat = 13) -> AnyView {
            AnyView(SourceTextEditor(file: file, font: .monospacedSystemFont(ofSize: size, weight: .regular),
                palette: .theme(dark: true), wrapLines: false, longLineDisplayWidth: .expanded,
                isFocused: false, canFocus: { false }))
        }
        let host = NSHostingView(rootView: sourceView())
        let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 760, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func sourceEditor() -> NativeCodeTextView? {
            (file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView
        }
        func ready(at offset: Int? = nil) -> Bool {
            host.layoutSubtreeIfNeeded()
            guard let editor = sourceEditor(), let syntax = editor.syntaxCoordinator else { return false }
            let viewport = editor.syntaxVisibleRanges()
            return !viewport.isEmpty && viewport.isSubset(of: syntax.valid)
                && (offset.map { viewport.contains($0) } ?? true)
        }
        func geometry() -> String { Self.geometry(for: sourceEditor()) }

        try await settle("initial source", details: geometry) { ready() }
        let editor = try XCTUnwrap(sourceEditor())
        let document = try XCTUnwrap(editor.textStorage)
        let tail = (source as NSString).range(of: "token836")
        let target = (source as NSString).range(of: "token400")
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)

        editor.scrollRangeToVisible(tail)
        editor.scrollRangeToVisible(target)
        try await settle("latest vertical jump to \(target.location)", details: geometry) { ready(at: target.location) }
        editor.scrollRangeToVisible(tail)
        try await settle("tail jump to \(tail.location)", details: geometry) { ready(at: tail.location) }
        let scrolledY = clip.bounds.origin.y
        XCTAssertGreaterThan(scrolledY, 1000)

        let beforeHorizontal = editor.syntaxVisibleRanges()
        clip.scroll(to: NSPoint(x: 2800, y: scrolledY))
        if let scroll = editor.enclosingScrollView { scroll.reflectScrolledClipView(clip) }
        try await settle("horizontal change", details: geometry) {
            clip.bounds.origin.x > 100 && ready() && editor.syntaxVisibleRanges() != beforeHorizontal
        }

        window.setContentSize(NSSize(width: 590, height: 345))
        host.rootView = sourceView(size: 16)
        try await settle("resize and font", details: geometry) { editor.font?.pointSize == 16 && ready() }
        XCTAssertTrue(sourceEditor() === editor)
        XCTAssertTrue(editor.textStorage === document)

        host.rootView = AnyView(Color.clear)
        try await settle("detach", details: geometry) { file.editorView == nil && editor.syntaxCoordinator == nil }
        host.rootView = sourceView(size: 16)
        try await settle("background return", details: geometry) { sourceEditor() === editor && ready() }
        XCTAssertTrue(editor.textStorage === document)
        XCTAssertEqual(Data(editor.string.utf8), bytes)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testTwoRealNativeWindowsShareNoViewportOrRetirementState() async throws {
        let editors = [NativeCodeTextView(), NativeCodeTextView()]
        let inputs = ["func swiftWindow() {}\n", "const JS_WINDOW = 42;\n"]
        let paths = ["left.swift", "right.js"]
        let windows = editors.enumerated().map { index, editor in
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 760, height: 400))
            scroll.contentView = NativeCodeClipView()
            scroll.documentView = editor
            editor.frame = scroll.bounds
            editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            editor.string = inputs[index]
            editor.updateSyntaxHighlighting(for: paths[index])
            let window = NSWindow(contentRect: NSRect(x: CGFloat(-1800 - index * 30), y: -1800, width: 760, height: 400),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            window.orderBack(nil)
            // Both provide independently laid-out native content without
            // making either window key or requesting the user's desktop.
            scroll.layoutSubtreeIfNeeded()
            editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
            editor.needsLayout = true
            editor.layoutSubtreeIfNeeded()
            return window
        }
        defer {
            for editor in editors { editor.retireNativeDocument() }
            for window in windows { window.contentView = nil; window.close() }
        }
        func describe() -> String { editors.map { Self.geometry(for: $0) }.joined(separator: " / ") }
        try await settle("two independent native windows", details: describe) {
            editors.allSatisfy { editor in
                editor.layoutSubtreeIfNeeded()
                let visible = editor.syntaxVisibleRanges()
                return !visible.isEmpty && visible.isSubset(of: editor.syntaxCoordinator?.valid ?? [])
            }
        }
        let left = try XCTUnwrap(editors[0].syntaxCoordinator)
        let right = try XCTUnwrap(editors[1].syntaxCoordinator)
        let rightBefore = right.valid
        XCTAssertFalse(left.tsClient === right.tsClient)
        editors[0].retireNativeDocument()
        windows[0].contentView = nil
        XCTAssertTrue(editors[1].syntaxCoordinator === right)
        XCTAssertEqual(right.valid, rightBefore)
        let rightSnapshot = try await right.tsClient.syntaxSnapshot()
        XCTAssertEqual(Data(rightSnapshot.text.utf8), Data(inputs[1].utf8))
    }

    private static func geometry(for editor: NativeCodeTextView?) -> String {
        guard let editor else { return "unmounted" }
        let bounds = editor.enclosingScrollView?.contentView.bounds ?? .zero
        let visible = editor.syntaxVisibleRanges()
        let native = editor.nativeLayoutManager.textViewportLayoutController.viewportRange.map {
            NSRange($0, in: editor.nativeContentManager)
        } ?? NSRange(location: NSNotFound, length: 0)
        let valid = editor.syntaxCoordinator?.valid ?? []
        return "clip=\(bounds) native=\(native) visible=\(visible.first ?? -1):\(visible.last ?? -1) valid=\(valid.first ?? -1):\(valid.last ?? -1) font=\(editor.font?.pointSize ?? 0)"
    }

    func testEditableDiffFoldsCannotValidateHiddenTextBeforeItIsRevealed() async throws {
        let original = (0..<900).map { "let value\($0) = \($0) // 中文👋\n" }.joined()
        let changed = original.replacingOccurrences(of: "value450 = 450", with: "value450 = 999")
        let core = DiffCore.compute(oldText: original, newText: changed)
        let projection = DiffComputation.build(core: core, revealedLines: [])
        let offsets = core.newLines.map(\.utf16Range.location)
        let folds = DiffEditFold.sourceFolds(in: projection.unified, lineCount: offsets.count)
        XCTAssertFalse(folds.isEmpty)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -2200, y: -1800, width: 800, height: 470),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderBack(nil)
        defer { pane.retireNativeDocument(); window.contentView = nil; window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(changed)
        pane.textView.updateSyntaxHighlighting(for: "fixture.swift")
        let decorations = DiffDecorations.edit(state: projection.editState, snapshotOffsets: offsets,
                                               lineCount: offsets.count, ghostBlocks: [])
        pane.setEditingFolds(folds, baseDecorations: decorations, revision: 1)
        let view = pane.textView
        let target = (changed as NSString).range(of: "value450")
        let hidden = (changed as NSString).range(of: "value80")
        func validate(_ offset: Int) -> Bool {
            pane.layoutSubtreeIfNeeded()
            let range = view.syntaxVisibleRanges()
            return range.contains(offset) && view.syntaxCoordinator?.valid.contains(offset) == true
        }
        try await settle("folded target") { validate(target.location) }
        let owner = try XCTUnwrap(view.syntaxCoordinator)
        XCTAssertFalse(view.syntaxVisibleRanges().contains(hidden.location))
        XCTAssertFalse(owner.valid.contains(hidden.location))
        XCTAssertGreaterThan(view.syntaxVisibleRanges().rangeView.count, 1)
        pane.setEditingFolds([], baseDecorations: decorations, revision: 2)
        view.scrollRangeToVisible(hidden)
        try await settle("revealed target") { validate(hidden.location) }
        XCTAssertTrue(view.syntaxCoordinator === owner)
        XCTAssertEqual(Data(view.string.utf8), Data(changed.utf8))
    }

    func testRepeatedVisibleRequestsInTheSameLargeEmbeddedFragment() async throws {
        let fragment = (0..<2400).map { "let item\($0) = \($0) // 中文👋\n" }.joined()
        let source = "```swift\n" + fragment + "```\n"
        let markdown = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.md"))
        let swift = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let root = SyntaxSourcePreparation(language: markdown, text: source).root
        defer { root.retire() }
        let snapshot = try await root.syntaxSnapshot()
        let cache = HighlightQueryCache.shared
        let rootLookup = await cache.query(for: markdown)
        let injectionLookup = await cache.query(for: markdown, kind: .injections)
        let childLookup = await cache.query(for: swift)
        let query = try XCTUnwrap(rootLookup)
        let injections = try XCTUnwrap(injectionLookup)
        let child = try XCTUnwrap(childLookup)
        let index = try XCTUnwrap(swift.grammarIndex)
        var timings: [Double] = []
        for row in [100, 103, 106, 109] {
            let marker = (source as NSString).range(of: "let item\(row)")
            let coverage = marker.location..<marker.location + 900
            let request = SyntaxViewportQuery.Requests(
                ranges: IndexSet(integersIn: coverage), highlights: query,
                injections: injections, childQueries: [index: child]
            )
            let started = ContinuousClock.now
            let result = await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
            let elapsed = started.duration(to: .now).components
            guard case .complete(let applied) = result else { return XCTFail("Incomplete embedded query") }
            XCTAssertTrue(applied.waitingForChildren.isEmpty)
            XCTAssertTrue(applied.runs.contains { $0.range.location == marker.location && $0.name.hasPrefix("keyword") })
            XCTAssertTrue(applied.runs.allSatisfy {
                coverage.lowerBound <= $0.range.location && NSMaxRange($0.range) <= coverage.upperBound
            })
            timings.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
        print("P2_EMBEDDED_REPEAT source_bytes=\(source.utf8.count) coverage=900 query_ms=\(timings)")
    }

    private func settle(_ stage: String, details: () -> String = { "" },
                        _ condition: () -> Bool) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            guard ContinuousClock.now < stop else {
                let witness = "\(stage): \(details())"
                print("P2_VIEWPORT_STAGE_TIMEOUT \(witness)")
                XCTFail(witness)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(4))
        }
        print("P2_VIEWPORT_STAGE \(stage): \(details())")
    }

    func testDisjointCoverageClipsAFullMultilineCaptureWithoutPaintingTheGap() async throws {
        let source = "let leading = 1\n/* first 中文👋\nhidden filler\nlast */\nlet trailing = 2\n"
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let root = SyntaxSourcePreparation(language: language, text: source).root
        defer { root.retire() }
        let sourceText = source as NSString
        let first = sourceText.range(of: "first 中文👋")
        let last = sourceText.range(of: "last")
        let hidden = sourceText.range(of: "hidden filler")
        var coverage = IndexSet(integersIn: first.location..<NSMaxRange(first))
        coverage.insert(integersIn: last.location..<NSMaxRange(last))
        let current = try await root.syntaxSnapshot()
        let lookup = await HighlightQueryCache.shared.query(for: language)
        let query = try XCTUnwrap(lookup)
        let awaitable = await SyntaxViewportQuery.evaluate(
            .init(ranges: coverage, highlights: query), snapshot: current
        )
        guard case .complete(let result) = awaitable else { return XCTFail("A bounded match was not delivered") }
        XCTAssertTrue(result.waitingForChildren.isEmpty)
        let comments = result.runs.filter { $0.name == "comment" }
        XCTAssertEqual(comments.map(\.range), [first, last])
        XCTAssertTrue(result.runs.allSatisfy { NSIntersectionRange($0.range, hidden).length == 0 })
        XCTAssertEqual(Data(current.text.utf8), Data(source.utf8))
    }
}

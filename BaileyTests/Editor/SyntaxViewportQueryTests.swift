import AppKit
import SwiftUI
import SwiftTreeSitter
import TreeSitterClient
import XCTest
@testable import Bailey

@MainActor
final class SyntaxViewportQueryTests: XCTestCase {
    func testBundledSwiftQueryPreservesNamedDeclarationsAndCallTargets() async throws {
        let source = """
        protocol NativeRunner { func run(_ block: () -> Void) async throws }
        struct Node<Value> {
            let value: Value
            init(_ value: Value) { self.value = value }
            init?(valid: Value, predicate: (Value) -> Bool) {
                guard predicate(valid) else { return nil }
                self.init(valid)
            }
            init!(fallback value: Value) { self.init(value) }
            static func create(_ value: Value) -> Self { .init(value) }
            func map<T>(_ transform: (Value) -> T) -> Node<T> { Node<T>(transform(value)) }
            func map(_ value: Value) -> Self { Node(value) }
        }
        extension Node where Value == Int {
            func dependent() -> Self { .init(value) }
            private func named() { print(value) }
        }
        """
        let independentPatterns = """
        (function_declaration (simple_identifier) @method)
        (function_declaration ["init" @constructor])
        (call_expression (simple_identifier) @function.call)
        (call_expression (navigation_expression (navigation_suffix (simple_identifier) @function.call)))
        """
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let grammar = try XCTUnwrap(language.grammarIndex)
        let expected = try XCTUnwrap(SyntaxLanguage.compileQuery(grammarIndex: grammar, data: Data(independentPatterns.utf8)))
        let bundled = await HighlightQueryCache.shared.query(for: language)
        let actual = try XCTUnwrap(bundled)
        let parser = Parser()
        try parser.setLanguage(language.parser)
        let tree = try XCTUnwrap(parser.parse(source))
        let context = SwiftTreeSitter.Predicate.Context(string: source)
        let oracle = expected.execute(in: tree).resolve(with: context).highlights()
        let relevant: Set<String> = ["method", "constructor", "function.call"]

        XCTAssertEqual(oracle.filter { $0.name == "method" }.count, 5)
        XCTAssertEqual(oracle.filter { $0.name == "constructor" }.count, 3)
        XCTAssertEqual(oracle.filter { $0.name == "function.call" }.count, 6)
        XCTAssertEqual(actual.execute(in: tree).resolve(with: context).highlights().filter {
            relevant.contains($0.name)
        }, oracle, "Ranges, points, capture kind and order must all stay the same")
    }

    func testMountedMarkdownSourceTracksCurrentClipWithoutRecreatingNavigationArea() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bailey-markdown-tracking-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "README.md")
        let source = (0..<130).map { "[Link \($0)](#section-\($0))\n\n" }.joined()
        try Data(source.utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        func sourcePane() -> AnyView {
            AnyView(FileViewerView(file: file, isFocused: false, canFocus: { false }))
        }
        let host = NSHostingView(rootView: sourcePane())
        let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 820, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func editor() -> FocusReportingTextView? {
            (file.editorView as? NSScrollView)?.documentView as? FocusReportingTextView
        }
        try await settle("source mounted with actual navigation") {
            host.layoutSubtreeIfNeeded()
            guard let editor = editor() else { return false }
            return editor.window === window && editor.navigationCoordinator != nil
        }
        let original = try XCTUnwrap(editor())
        let coordinator = try XCTUnwrap(original.navigationCoordinator as? SourceTextEditor.Coordinator)
        // NSTextView has its own tracker with overlapping flags. Isolate the
        // editor's actual registrations by exercising our navigation binding.
        func rebindAndIdentifyArea() throws -> NSTrackingArea {
            coordinator.unbindNavigation()
            let before = Set(original.trackingAreas.map(ObjectIdentifier.init))
            coordinator.bindNavigation({ _ in false }, directory: nil, to: original)
            let attached = original.trackingAreas.filter { !before.contains(ObjectIdentifier($0)) }
            XCTAssertEqual(attached.count, 1, "A live navigation attachment owns one area")
            return try XCTUnwrap(attached.first)
        }
        let area = try rebindAndIdentifyArea()
        XCTAssertTrue(area.options.contains(.inVisibleRect))

        original.updateTrackingAreas()
        XCTAssertTrue(original.trackingAreas.contains { $0 === area },
                      "AppKit tracking refresh must not replace an automatic area")
        let target = (source as NSString).range(of: "Link 120")
        original.scrollRangeToVisible(target)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(original.enclosingScrollView?.contentView.bounds.origin.y ?? 0, 0)
        XCTAssertTrue(original.trackingAreas.contains { $0 === area })

        host.rootView = AnyView(Color.clear)
        try await settle("source detached") { host.layoutSubtreeIfNeeded(); return file.editorView == nil }
        XCTAssertFalse(original.trackingAreas.contains { $0 === area }, "The detached editor releases its own area")
        host.rootView = sourcePane()
        try await settle("source remounted") {
            host.layoutSubtreeIfNeeded()
            return editor() === original && original.navigationCoordinator === coordinator
        }
        XCTAssertFalse(try rebindAndIdentifyArea() === area)
        XCTAssertEqual(Data(original.string.utf8), try Data(contentsOf: path))
    }

    func testRestoredRealFileQueriesVisibleGlyphsBeforeAnyOffscreenPrefix() async throws {
        let source = (0..<900).map { "func sample\($0)() { let value = \"中文👋\" }\r\n" }.joined()
        try await assertRestoredViewport(fileName: "fixture.swift", source: source, scrollY: 7_500,
                                         minimumOffset: 1_024, embedsSyntax: false)
    }

    func testRestoredMarkdownFirstQueryUsesTheActualPositionedEmbeddedViewport() async throws {
        let source = (0..<550).map { section in
            let lines = (0..<14).map { "let item\(section)_\($0) = \($0) // 中文👋\n" }.joined()
            return "# Heading \(section)\n\n```swift\n" + lines + "```\n\n"
        }.joined()
        XCTAssertGreaterThan(source.utf8.count, 256 * 1_024)
        try await assertRestoredViewport(fileName: "fixture.md", source: source, scrollY: 52_000,
                                         minimumOffset: 32_768, embedsSyntax: true)
    }

    private func assertRestoredViewport(fileName: String, source: String, scrollY: Double,
                                        minimumOffset: Int, embedsSyntax: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bailey-visible-source-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: fileName)
        try Data(source.utf8).write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        file.editorState.scrollY = scrollY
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
            if let scroll = file.editorView as? NSScrollView, abs(scroll.contentView.bounds.origin.y - scrollY) < 1,
               let editor = scroll.documentView as? NativeCodeTextView, let syntax = editor.syntaxCoordinator {
                let actual = editor.syntaxVisibleRanges()
                if let first = actual.first, first > minimumOffset, !syntax.valid.isEmpty, actual.isSubset(of: syntax.valid) {
                    XCTAssertEqual(syntax.valid, actual, "First finished coverage is actual visible native glyphs only")
                    XCTAssertFalse(syntax.valid.contains(first - 1))
                    if embedsSyntax {
                        XCTAssertFalse(syntax.injectionTrees.isEmpty)
                        XCTAssertTrue(syntax.injectionTrees.keys.allSatisfy { $0.intersects(actual) })
                        XCTAssertTrue(syntax.injectionTrees.keys.flatMap(\.ranges).allSatisfy {
                            $0.bytes.lowerBound / 2 > minimumOffset
                        }, "The early real viewport must not query an offscreen Markdown prefix")
                    }
                    let nativeString = try XCTUnwrap(editor.textStorage?.string)
                    XCTAssertEqual(Data(nativeString.utf8), Data(source.utf8))
                    print("P2_VIEWPORT_FIRST source_units=\(source.utf16.count) glyphs_first=\(first) query_coverage=\(actual.count) intervals=\(actual.rangeView.count)")
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(3))
        } while ContinuousClock.now < stop
        let editor = (file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView
        let revision = editor?.syntaxCoordinator?.tsClient.currentRevision
        let layerCount = editor?.syntaxCoordinator?.injectionTrees.count
        XCTFail("Restored viewport: requested Y \(scrollY), minimum offset \(minimumOffset), source bytes \(source.utf8.count), "
                + "revision \(String(describing: revision)), layers \(String(describing: layerCount)); \(Self.geometry(for: editor))")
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
        let inputs = ["```javascript\nconst LEFT_WINDOW = 63;\n```\n", "<script>const RIGHT_WINDOW = 42;</script>\n"]
        let paths = ["left.md", "right.html"]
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
        let leftChild = try XCTUnwrap(left.injectionTrees.values.first)
        let rightChild = try XCTUnwrap(right.injectionTrees.values.first)
        XCTAssertEqual(left.injectionTrees.count, 1)
        XCTAssertEqual(right.injectionTrees.count, 1)
        XCTAssertEqual(left.injectionTrees.keys.first?.language,
                       SyntaxHighlighting.language(for: "child.js"))
        XCTAssertEqual(right.injectionTrees.keys.first?.language, left.injectionTrees.keys.first?.language)
        XCTAssertFalse(leftChild === rightChild, "Shared JS queries do not make the owned source trees interchangeable")
        editors[0].retireNativeDocument()
        windows[0].contentView = nil
        XCTAssertTrue(left.injectionTrees.isEmpty)
        XCTAssertTrue(editors[1].syntaxCoordinator === right)
        XCTAssertEqual(right.valid, rightBefore)
        XCTAssertTrue(right.injectionTrees.values.first === rightChild)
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
        let decorations = DiffDecorations.edit(state: projection.editState,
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
        var uncachedMilliseconds: [Double] = [], retainedMilliseconds: [Double] = []
        var retained: [SyntaxInjectionKey: Tree] = [:]
        for row in [100, 103, 106, 109] {
            let marker = (source as NSString).range(of: "let item\(row)")
            let coverage = marker.location..<marker.location + 900
            let request = SyntaxViewportQuery.Requests(
                ranges: IndexSet(integersIn: coverage), highlights: query,
                injections: injections, childQueries: [index: child], rootLanguage: markdown
            )
            let uncachedStart = ContinuousClock.now
            let uncached = await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
            uncachedMilliseconds.append(Self.ms(since: uncachedStart))
            guard case .complete(let expected) = uncached else { return XCTFail("Incomplete uncached query") }
            var reuse = request
            reuse.layerTrees = retained
            let retainedStart = ContinuousClock.now
            let result = await SyntaxViewportQuery.evaluate(reuse, snapshot: snapshot)
            retainedMilliseconds.append(Self.ms(since: retainedStart))
            guard case .complete(let actual) = result else { return XCTFail("Incomplete retained query") }
            XCTAssertEqual(actual.runs, expected.runs)
            XCTAssertTrue(actual.waitingForChildren.isEmpty)
            XCTAssertTrue(actual.runs.contains { $0.range.location == marker.location && $0.name.hasPrefix("keyword") })
            XCTAssertTrue(actual.runs.allSatisfy {
                coverage.lowerBound <= $0.range.location && NSMaxRange($0.range) <= coverage.upperBound
            })
            XCTAssertEqual(actual.layerTrees.count, 1)
            let key = try XCTUnwrap(actual.layerTrees.keys.first)
            let actualTree = try XCTUnwrap(actual.layerTrees[key])
            XCTAssertFalse(actualTree === expected.layerTrees[key], "Independent control parses the same real included bytes")
            if let oldTree = retained[key] { XCTAssertTrue(actualTree === oldTree, "A new viewport reuses the same exact immutable tree") }
            retained = actual.layerTrees
        }
        print("P3_EMBEDDED_REPEAT source_bytes=\(source.utf8.count) coverage=900 uncached_ms=\(uncachedMilliseconds) retained_ms=\(retainedMilliseconds)")
    }

    func testAdjacentLargeInjectedFencesCompleteBothVisibleParentsAndKeepPrecedence() async throws {
        let swiftText = (0..<1_500).map { "let swiftLine\($0) = \($0) // 中文👋\n" }.joined()
        let goText = "package fixture\n" + (0..<1_500).map { "var goLine\($0) = \($0) // 中文👋\n" }.joined()
        let source = "# Source fixture\n\n```swift\n" + swiftText + "```\n\n```go\n" + goText + "```\n"
        let markdown = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.md"))
        let swift = try XCTUnwrap(SyntaxHighlighting.language(for: "fragment.swift"))
        let go = try XCTUnwrap(SyntaxHighlighting.language(for: "fragment.go"))
        let preparationStart = ContinuousClock.now
        let root = SyntaxSourcePreparation(language: markdown, text: source).root
        defer { root.retire() }
        let snapshot = try await root.syntaxSnapshot()
        let rootMilliseconds = Self.ms(since: preparationStart)
        let cache = HighlightQueryCache.shared
        let rootLookup = await cache.query(for: markdown)
        let injectionLookup = await cache.query(for: markdown, kind: .injections)
        let swiftLookup = await cache.query(for: swift)
        let goLookup = await cache.query(for: go)
        let rootQuery = try XCTUnwrap(rootLookup), injections = try XCTUnwrap(injectionLookup)
        let swiftQuery = try XCTUnwrap(swiftLookup), goQuery = try XCTUnwrap(goLookup)
        let text = source as NSString
        let swiftToken = text.range(of: "1496 //")
        let goToken = text.range(of: "3 //", range: text.range(of: "var goLine3 = 3 //"))
        let expectedRange = swiftToken.location - 28..<goToken.location + 24
        let viewport = IndexSet(integersIn: expectedRange)
        let request = SyntaxViewportQuery.Requests(ranges: viewport, highlights: rootQuery, injections: injections,
            childQueries: [try XCTUnwrap(swift.grammarIndex): swiftQuery, try XCTUnwrap(go.grammarIndex): goQuery],
            rootLanguage: markdown)

        // Independent native contiguous oracle per resolved content node.
        // This fixture has no quote holes or combined syntax and therefore
        // the original fragment can be parsed alone with the same offsets.
        let oracle: [SyntaxLanguage: String] = [swift: swiftText, go: goText]
        let oracleQueries: [SyntaxLanguage: Query] = [swift: swiftQuery, go: goQuery]
        var expected: [SyntaxColorSpan] = []
        for language in [swift, go] {
            let fragment = try XCTUnwrap(oracle[language])
            let start = text.range(of: fragment).location
            let parser = Parser()
            try parser.setLanguage(language.parser)
            let tree = try XCTUnwrap(parser.parse(fragment))
            let query = try XCTUnwrap(oracleQueries[language])
            for item in query.execute(in: tree).resolve(with: .init(string: fragment)).highlights()
                where !SyntaxHighlightCoordinator.ignoredCaptures.contains(item.name) {
                let offset = NSRange(location: start + item.range.location, length: item.range.length)
                let visible = NSIntersectionRange(offset, NSRange(expectedRange))
                if visible.length != 0 { expected.append(.init(range: visible, name: item.name)) }
            }
        }
        let baseValue = await SyntaxViewportQuery.evaluate(.init(ranges: viewport, highlights: rootQuery), snapshot: snapshot)
        guard case .complete(let base) = baseValue else { return XCTFail("Root-only oracle failed") }
        expected.insert(contentsOf: base.runs, at: 0)
        var timings: [Double] = []
        for _ in 0..<11 {
            let begin = ContinuousClock.now
            let value = await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
            timings.append(Self.ms(since: begin))
            guard case .complete(let result) = value else { return XCTFail("Both truly visible layers must complete") }
            XCTAssertEqual(Set(result.layerTrees.keys.map(\.language)), [swift, go])
            XCTAssertTrue(result.waitingForChildren.isEmpty)
            XCTAssertEqual(result.runs, expected, "Fresh native fragment capture order and exact source positions")
        }
        print("P3_SIBLING_NATIVE utf8Bytes=\(source.utf8.count) viewportUTF16=\(viewport.count) rootReadyMs=\(rootMilliseconds) independentTwoQueryMs=\(Array(timings.dropFirst()))")
        #if DEBUG
        let bothEntered = expectation(description: "Both live included-range C readers have started")
        bothEntered.expectedFulfillmentCount = 2
        let resume = DispatchSemaphore(value: 0)
        let obsolete = Task {
            await SyntaxViewportQuery.$testingCheckpoint.withValue({ point in
                guard case .childParser = point else { return }
                XCTAssertFalse(Thread.isMainThread)
                bothEntered.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }) {
                await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
            }
        }
        defer {
            obsolete.cancel()
            resume.signal()
            resume.signal()
        }
        await fulfillment(of: [bothEntered], timeout: 3)
        obsolete.cancel()
        let rootViewport = IndexSet(integersIn: 0..<21)
        let newest = await SyntaxViewportQuery.evaluate(
            .init(ranges: rootViewport, highlights: rootQuery, injections: injections, rootLanguage: markdown),
            snapshot: snapshot)
        guard case .complete(let current) = newest else { return XCTFail("The new non-overlapping viewport stays available") }
        XCTAssertTrue(current.layerTrees.isEmpty)
        XCTAssertFalse(current.runs.isEmpty)
        resume.signal()
        resume.signal()
        let oldValue = await obsolete.value
        guard case .cancelled = oldValue else { return XCTFail("No child tree or capture may come back from the old pair") }
        #endif
    }

    private static func ms(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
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

    func testPHPCombinesSeparatedHTMLAndNestedJavaScriptWithoutPaintingPHPGap() async throws {
        let source = """
        <?php $header = 1;?>
        <script>const greeting = "front<?php echo $middlePHP ?>back";
        const answer = 42;</script>
        """
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.php"))
        let root = SyntaxSourcePreparation(language: language, text: source).root
        defer { root.retire() }
        let result = try await injectionFixture("fixture.php", source, childPaths: ["fragment.html", "fragment.js"],
            visible: ["front", "back", "middlePHP", "42"], preparedRoot: root)
        XCTAssertEqual(winner(result, "front", in: source), "string")
        XCTAssertEqual(winner(result, "back", in: source), "string")
        XCTAssertEqual(winner(result, "42", in: source), "number")
        let php = (source as NSString).range(of: "middlePHP")
        XCTAssertFalse(result.runs.contains { $0.name == "string" && NSIntersectionRange($0.range, php).length > 0 })

        let replacement = "<?php echo $middlePHP; ?>"
        root.replaceContent(replacement)
        let retired = try await injectionFixture("fixture.php", replacement,
            childPaths: ["fragment.html", "fragment.js"], visible: ["middlePHP"], preparedRoot: root)
        XCTAssertFalse(retired.runs.contains { $0.name == "string" || $0.name == "number" })
    }

    func testIncludedRangeAssignmentRejectsOverlapAndEmptyResetsOnlyExplicitly() throws {
        let source = ["let a = 1", "let b = 2", "let c = 3", ""].joined(separator: "\n")
        let width: UInt32 = 20
        func row(_ row: UInt32) -> TSRange {
            TSRange(points: Point(row: row, column: 0)..<Point(row: row + 1, column: 0),
                    bytes: row * width..<(row + 1) * width)
        }
        let parser = Parser()
        try parser.setLanguage(try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift")).parser)
        func declarationCount() throws -> Int {
            try XCTUnwrap(parser.parse(source)?.rootNode).namedChildCount
        }
        XCTAssertEqual(try declarationCount(), 3)
        let combined = [row(0), row(2)]
        try parser.setIncludedRanges(combined)
        XCTAssertEqual(parser.includedRanges, combined)
        XCTAssertEqual(try declarationCount(), 2)
        XCTAssertThrowsError(try parser.setIncludedRanges([row(2), row(0)]))
        XCTAssertThrowsError(try parser.setIncludedRanges([row(0), row(0)]))
        XCTAssertEqual(parser.includedRanges, combined, "Native rejection must be surfaced; C does not clear old ranges")
        try parser.setIncludedRanges([])
        XCTAssertEqual(try declarationCount(), 3)
    }

    func testMarkdownFindsNestedHTMLScriptAndStyleAlongsideYAML() async throws {
        let source = """
        ---
        weight: 731
        ---

        <script>
        const answer = 842;
        </script>

        > <style>
        > .note { width: 953px; }
        > </style>

        > ```javascript
        > const quoted = 764;
        > ```
        """
        let markdown = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.md"))
        let root = SyntaxSourcePreparation(language: markdown, text: source).root
        defer { root.retire() }
        let result = try await injectionFixture("fixture.md", source,
            childPaths: ["fragment.html", "fragment.js", "fragment.css", "fragment.yaml"],
            visible: ["731", "842", "953", "764", "> .note"], preparedRoot: root)
        XCTAssertEqual(winner(result, "731", in: source), "number", "Existing direct YAML still paints")
        XCTAssertEqual(winner(result, "842", in: source), "number", "HTML script nested inside Markdown")
        XCTAssertEqual(winner(result, "953", in: source), "number", "HTML style nested inside a Markdown quote")
        XCTAssertEqual(winner(result, "764", in: source), "number", "A quoted fence retains JavaScript punctuation")

        let prefix = NSRange(location: (source as NSString).range(of: "> .note").location, length: 2)
        let prefixOffsets = IndexSet(integersIn: prefix.location..<NSMaxRange(prefix))
        let snapshot = try await root.syntaxSnapshot()
        let cache = HighlightQueryCache.shared
        let highlights = await cache.query(for: markdown)
        let injection = await cache.query(for: markdown, kind: .injections)
        let rootOnly = await SyntaxViewportQuery.evaluate(
            .init(ranges: prefixOffsets, highlights: try XCTUnwrap(highlights)), snapshot: snapshot)
        guard case .complete(let unmodified) = rootOnly else { return XCTFail("Incomplete Markdown-only control") }
        let actual = result.runs.compactMap { span -> SyntaxColorSpan? in
            let clipped = NSIntersectionRange(span.range, prefix)
            return clipped.length == 0 ? nil : SyntaxColorSpan(range: clipped, name: span.name)
        }
        XCTAssertEqual(actual, unmodified.runs, "Both exact quote-prefix code units keep root-only captures")
        let cssNumber = (source as NSString).range(of: "953")
        let htmlSites = try XCTUnwrap(injection).execute(in: snapshot.tree)
            .resolve(with: .init(string: source)).injections().filter { item in
                item.language == "html" && item.ranges.contains { NSIntersectionRange($0.bytes.range, cssNumber) == cssNumber }
            }
        XCTAssertEqual(htmlSites.count, 1, "The real injected HTML includes the visible CSS source")
        XCTAssertFalse(htmlSites.contains { $0.ranges.contains { NSIntersectionRange($0.bytes.range, prefix).length > 0 } },
                       "The two Markdown source units are not sent to the child parser")
    }

    func testDirectHTMLScriptAndStyleRemainVisible() async throws {
        let source = "<script>const n = 842;</script>\n<style>.note { width: 953px; }</style>"
        let result = try await injectionFixture("fixture.html", source, childPaths: ["fragment.js", "fragment.css"],
                                               visible: ["842", "953"])
        XCTAssertEqual(winner(result, "842", in: source), "number")
        XCTAssertEqual(winner(result, "953", in: source), "number")
    }

    func testRustMacroKeepsIncludedChildTokens() async throws {
        let source = #"example! { let needle = "中文Rust👋"; }"#
        let result = try await injectionFixture("fixture.rs", source, childPaths: ["fragment.rs"], visible: ["中文Rust👋"])
        XCTAssertEqual(winner(result, "中文Rust👋", in: source), "string")

        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.rs"))
        let parser = Parser()
        try parser.setLanguage(language.parser)
        let tree = try XCTUnwrap(parser.parse(source))
        let resources = await HighlightQueryCache.shared.query(for: language, kind: .injections)
        let builtIn = try XCTUnwrap(resources)
        let defaultQuery = """
        ((macro_invocation (token_tree) @injection.content) (#set! injection.language "rust"))
        """
        let ordinary = try XCTUnwrap(SyntaxLanguage.compileQuery(
            grammarIndex: try XCTUnwrap(language.grammarIndex), data: Data(defaultQuery.utf8)))
        let context = SwiftTreeSitter.Predicate.Context(string: source)
        let selected = (source as NSString).range(of: "中文Rust👋")
        let whole = try XCTUnwrap(builtIn.execute(in: tree).resolve(with: context).injections().first)
        XCTAssertTrue(whole.ranges.contains { NSIntersectionRange($0.bytes.range, selected) == selected })
        XCTAssertFalse(ordinary.execute(in: tree).resolve(with: context).injections().contains {
            $0.ranges.contains { NSIntersectionRange($0.bytes.range, selected).length > 0 }
        }, "The bundled valueless include-children property changes the real token-tree ranges")
    }

    private func winner(_ result: SyntaxViewportTokens, _ marker: String, in source: String) -> String? {
        let offset = (source as NSString).range(of: marker).location
        return result.runs.last(where: { NSLocationInRange(offset, $0.range) })?.name
    }

    private func injectionFixture(_ path: String, _ source: String, childPaths: [String],
                                  visible: [String], preparedRoot: TreeSitterClient? = nil) async throws -> SyntaxViewportTokens {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
        let cache = HighlightQueryCache.shared
        let root = preparedRoot ?? SyntaxSourcePreparation(language: language, text: source).root
        defer { if preparedRoot == nil { root.retire() } }
        let snapshot = try await root.syntaxSnapshot()
        let highlights = await cache.query(for: language)
        let injections = await cache.query(for: language, kind: .injections)
        var children: [Int: SwiftTreeSitter.Query] = [:]
        var childInjections: [Int: SwiftTreeSitter.Query] = [:]
        for child in childPaths {
            let kind = try XCTUnwrap(SyntaxHighlighting.language(for: child))
            let lookup = await cache.query(for: kind)
            let index = try XCTUnwrap(kind.grammarIndex)
            children[index] = try XCTUnwrap(lookup)
            if kind.injectionResource != nil {
                childInjections[index] = await cache.query(for: kind, kind: .injections)
            }
        }
        let text = source as NSString
        var coverage = IndexSet()
        for marker in visible {
            let located = text.range(of: marker)
            XCTAssertNotEqual(located.location, NSNotFound, marker)
            coverage.insert(integersIn: located.location..<NSMaxRange(located))
        }
        let actual = await SyntaxViewportQuery.evaluate(
            .init(ranges: coverage, highlights: try XCTUnwrap(highlights),
                  injections: try XCTUnwrap(injections), childQueries: children,
                  childInjections: childInjections, rootLanguage: language), snapshot: snapshot)
        guard case .complete(let result) = actual else { throw WorkspaceError.timedOut }
        XCTAssertTrue(result.waitingForChildren.isEmpty)
        XCTAssertTrue(result.runs.allSatisfy { coverage.contains(integersIn: $0.range.location..<NSMaxRange($0.range)) })
        XCTAssertEqual(Data(snapshot.text.utf8), Data(source.utf8))
        return result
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

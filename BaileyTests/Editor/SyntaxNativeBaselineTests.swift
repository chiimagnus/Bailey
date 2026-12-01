import AppKit
import CryptoKit
import SwiftUI
import SwiftTreeSitter
import TreeSitterClient
import XCTest
@testable import Bailey

@MainActor
private final class PendingSyntaxInput {
    private var continuation: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { continuation != nil }

    func park(_ input: NativeTextLineIndex) async -> NativeTextLineIndex {
        await withCheckedContinuation { continuation = $0 }
        return input // Deliberately emulate a result already finishing at cancellation.
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class SyntaxNativeBaselineTests: XCTestCase {
    private let clock = ContinuousClock()

    func testNativeSourceCanEditWhilePreparingAndDiscardsStaleOrClosedInput() async throws {
        let old = "let a = 1\r// 中文👋\r\n"
        let replacement = "let b = 1\n// 中文👋\n "
        XCTAssertEqual(old.utf16.count, replacement.utf16.count)
        let oldResult = await SyntaxSourcePreparation.prepareCoordinates(old)
        let initial = try XCTUnwrap(oldResult)
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let ready = NativeCodeTextView()
        ready.string = old
        var readySource = SyntaxSourcePreparation(language: language, text: old)
        readySource.coordinates = .ready(initial)
        ready.updateSyntaxHighlighting(for: "fixture.swift", preparation: readySource)
        XCTAssertTrue(ready.syntaxCoordinator?.tsClient === readySource.root)
        XCTAssertNotNil(ready.syntaxCoordinator, "Ready accepted coordinates need no deferred actor turn")
        ready.retireNativeDocument()

        for close in [false, true] {
            let gate = PendingSyntaxInput()
            defer { gate.release() }
            let pending = Task<NativeTextLineIndex?, Never> { await gate.park(initial) }
            let deadline = clock.now.advanced(by: .seconds(5))
            while !gate.isWaiting, clock.now < deadline { await Task.yield() }
            XCTAssertTrue(gate.isWaiting)

            let editor = NativeCodeTextView()
            editor.string = old
            var source = SyntaxSourcePreparation(language: language, text: old)
            source.coordinates = .pending(pending)
            editor.updateSyntaxHighlighting(for: "fixture.swift", preparation: source)
            XCTAssertNil(editor.syntaxCoordinator)
            XCTAssertEqual(Data(editor.string.utf8), Data(old.utf8),
                           "Usable native text does not wait on its syntax input")
            if close {
                editor.retireNativeDocument()
                XCTAssertTrue(pending.isCancelled)
                gate.release()
                _ = await pending.value
                await Task.yield()
                XCTAssertNil(editor.syntaxCoordinator)
                XCTAssertTrue(editor.string.isEmpty)
            } else {
                editor.insertText(replacement, replacementRange: NSRange(location: 0, length: old.utf16.count))
                XCTAssertTrue(pending.isCancelled)
                gate.release()
                _ = await pending.value
                while editor.syntaxCoordinator == nil, clock.now < deadline {
                    try await Task.sleep(for: .milliseconds(2))
                }
                let coordinator = try XCTUnwrap(editor.syntaxCoordinator)
                XCTAssertTrue(coordinator.tsClient === source.root, "Editing during mount transfers the same parser owner")
                let actual = try await coordinator.tsClient.syntaxSnapshot().tree
                let parser = Parser()
                try parser.setLanguage(XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift")).parser)
                let expected = try XCTUnwrap(parser.parse(replacement))
                XCTAssertEqual(actual.rootNode?.range, expected.rootNode?.range)
                XCTAssertEqual(actual.rootNode?.pointRange, expected.rootNode?.pointRange,
                               "A same-length edit still invalidates the old source coordinates")
                XCTAssertEqual(Data(editor.string.utf8), Data(replacement.utf8))
                editor.retireNativeDocument()
            }
        }
    }

    func testActualFileViewerRestoresScrollAndReopensWithoutReusingTheClosedParser() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "again.swift")
        let original = (0..<750).map { "func value\($0)() -> Int { \($0) } // 中文 👋\r\n" }.joined()
        let originalBytes = Data(original.utf8)
        try originalBytes.write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        func source(_ owner: FileTab) -> AnyView {
            AnyView(FileViewerView(file: owner, isFocused: false, canFocus: { false }))
        }
        let host = NSHostingView(rootView: source(file))
        let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 820, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        window.orderBack(nil)

        func settle(_ message: String, until ready: () -> Bool) async throws {
            let end = clock.now.advanced(by: .seconds(5))
            repeat {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(3))
            } while clock.now < end
            XCTFail(message)
        }
        func editor(_ owner: FileTab) -> NativeCodeTextView? {
            (owner.editorView as? NSScrollView)?.documentView as? NativeCodeTextView
        }
        try await settle("Original source did not mount") { editor(file)?.syntaxCoordinator != nil }
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let originalEditor = try XCTUnwrap(editor(file))
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: url.path))
        let queryResult = await HighlightQueryCache.shared.query(for: language)
        let query = try XCTUnwrap(queryResult)
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 480))
        scroll.reflectScrolledClipView(scroll.contentView)
        let parkedOrigin = scroll.contentView.bounds.origin
        XCTAssertGreaterThan(parkedOrigin.y, 0)
        weak var parkedParser = originalEditor.syntaxCoordinator
        host.rootView = AnyView(Color.clear)
        try await settle("Hidden source retained syntax") { file.editorView == nil && parkedParser == nil }
        host.rootView = source(file)
        try await settle("Restored source lost its native owner or scroll") {
            file.editorView === scroll && originalEditor.syntaxCoordinator != nil
                && scroll.contentView.bounds.origin == parkedOrigin
        }
        XCTAssertEqual(Data(originalEditor.string.utf8), originalBytes)
        file.retireContent()
        XCTAssertNil(originalEditor.syntaxCoordinator)
        XCTAssertTrue(originalEditor.string.isEmpty)
        let newBytes = Data("let changed = \"新👋\"\r\n".utf8)
        try newBytes.write(to: url, options: .atomic)
        let reopened = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { reopened.retireContent() }
        host.rootView = AnyView(source(reopened).id(reopened.id))
        try await settle("Closed path did not reopen as a new native source") { editor(reopened)?.syntaxCoordinator != nil }
        let fresh = try XCTUnwrap(editor(reopened))
        XCTAssertFalse(fresh === originalEditor)
        XCTAssertEqual(Data(fresh.string.utf8), newBytes)
        XCTAssertEqual(try Data(contentsOf: url), newBytes)
        XCTAssertTrue(HighlightQueryCache.shared.cached(language) === query)
    }

    /// The offscreen host measures glyph raster and native foreground delivery
    /// separately; neither timestamp is a colored frame from WindowServer.
    func testColdAndWarmFileTabsDeliverTheExpectedNativeForeground() async throws {
        let words = "func greet() -> Int {\n    let value = 42 // 中文 👋 e\u{301}\n    return value\n}\n"
        let ascii = "func greet() -> Int {\n    let value = 42 // one small sample\n    return value\n}\n"
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cold = try XCTUnwrap(SyntaxHighlighting.language(for: "check.swift"))
        let captures = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(for: "keyword.function",
                                                                          theme: SyntaxHighlighting.theme))
        let plain = try await sample(directory, file: "paint.txt", bytes: Data(words.utf8), token: "func",
                                     expected: captures, colored: false, label: "plain", wraps: false, size: 13)
        XCTAssertEqual(plain.expectedPixels, 0, "Wrong-color control must not be treated as syntax paint")
        let repeatCount = ProcessInfo.processInfo.environment["BAILEY_SYNTAX_BASELINE"] == "1" ? 30 : 1
        let firstCacheState = HighlightQueryCache.shared.isComplete(cold) ? "warm-before-test" : "cold-query"
        _ = try await sample(directory, file: "first.swift", bytes: Data(words.utf8), token: "func",
                             expected: captures, colored: true, label: firstCacheState, wraps: false, size: 13)
        XCTAssertNotNil(HighlightQueryCache.shared.cached(cold))
        for (name, source, wraps, size) in [("unicode", words, false, 13.0), ("ascii", ascii, true, 15.0)] {
            for run in 0..<repeatCount {
                _ = try await sample(directory, file: "\(name)-\(run).swift", bytes: Data(source.utf8), token: "func",
                                     expected: captures, colored: true, label: name, wraps: wraps, size: size)
            }
        }
    }

    func testLegacyUserCorpusReadDecodeAndNativeSourceOwner() async throws {
        guard let sampleRoot = ProcessInfo.processInfo.environment["BAILEY_ENCODING_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_ENCODING_ACCEPTANCE_ROOT to the existing encoding samples")
        }
        let root = URL(fileURLWithPath: sampleRoot, isDirectory: true)
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = LocalWorkspaceBackend.shared
        for name in ["UTF8-BOM-混合.md", "UTF16LE-混合.md", "UTF16BE-CRLF.md", "GBK-混合.md",
                     "GB18030-CRLF.md", "Shift-JIS-混合.md", "Latin1-CRLF.md", "Windows1252-混合.md"] {
            let original = root.appending(path: name)
            let copied = directory.appending(path: name)
            let sourceBytes = try Data(contentsOf: original)
            try sourceBytes.write(to: copied)
            let load = clock.now
            let bytes = try await backend.read(path: copied.path, maxBytes: 32 << 20)
            let read = clock.now
            let decoded = try await TextFileEncoding.decode(bytes, path: copied.path, backend: backend,
                                                            override: nil).get()
            let decodedAt = clock.now
            let file = FileTab(path: copied.path, backend: backend, workspaceIdentity: nil)
            let requested = clock.now
            try await file.waitForText()
            let ready = clock.now
            defer { file.retireContent() }
            XCTAssertTrue(file.text.utf16.elementsEqual(decoded.text.utf16))
            XCTAssertEqual(bytes, sourceBytes)
            XCTAssertTrue(decoded.preservesOriginalBytes)
            let (window, host) = mount(file, wraps: false, size: 13)
            defer { window.contentView = nil; window.close() }
            let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
            XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
            XCTAssertTrue(editor.string.utf16.elementsEqual(decoded.text.utf16))
            XCTAssertNotNil(editor.syntaxCoordinator)
            XCTAssertEqual(try Data(contentsOf: copied), sourceBytes)
            XCTAssertEqual(try Data(contentsOf: original), sourceBytes)
            print("SYNTAX_DECODE \(name) bytes=\(bytes.count) utf16Units=\(decoded.text.utf16.count) sha256=\(SHA256.hash(data: bytes)) readMS=\(ms(load, read)) decodeMS=\(ms(read, decodedAt)) separateOpenToAcceptedStorageMS=\(ms(requested, ready))")
            _ = host
        }
    }

    func testNativePredicateResolutionAndInjectedTokenDeliveryByStage() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = [
            ("predicates.js", (0..<24).map { "const UPPER_\($0) = lower\($0);\n" }.joined(), false),
            ("injections.md", "# 中文 👋\n\n```swift\nfunc greet() -> Int { return 42 }\n```\n", true),
        ]
        let count = ProcessInfo.processInfo.environment["BAILEY_SYNTAX_BASELINE"] == "1" ? 30 : 1
        for (name, source, hasInjection) in inputs {
            let url = directory.appendingPathComponent(name)
            let bytes = Data(source.utf8)
            try bytes.write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            let mountStart = clock.now
            let (window, host) = mount(file, wraps: false, size: 13)
            defer { file.retireContent(); window.contentView = nil; window.close() }
            let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
            let coordinator = try XCTUnwrap(editor.syntaxCoordinator)
            let language = try XCTUnwrap(SyntaxHighlighting.language(for: name))
            let cached = await HighlightQueryCache.shared.query(for: language,
                kind: hasInjection ? .injections : .highlights)
            let query = try XCTUnwrap(cached)
            let snapshot = try await coordinator.tsClient.syntaxSnapshot()
            let tree = snapshot.tree
            let visible = NSRange(location: 0, length: source.utf16.count)
            let tokenUTF16 = (source as NSString).range(of: hasInjection ? "func" : "UPPER_0")
            if hasInjection {
                let storage = try XCTUnwrap(editor.textStorage)
                XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
                let expectedColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
                    for: "keyword.function", theme: SyntaxHighlighting.theme))
                func injectionAttributeInstalled() -> Bool {
                    (storage.attribute(.foregroundColor, at: tokenUTF16.location, effectiveRange: nil)
                        as? NSColor) == expectedColor
                }
                editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
                editor.scheduleSyntaxViewport()
                while !injectionAttributeInstalled(), ms(mountStart, clock.now) < 5_000 {
                    try await Task.sleep(for: .milliseconds(4))
                }
                XCTAssertTrue(injectionAttributeInstalled())
                print("SYNTAX_NATIVE_PIPELINE \(name) mountToInjectedAttributeMS=\(ms(mountStart, clock.now))")
            }
            for run in 0..<count {
                let matchingStart = clock.now
                let cursor = query.execute(in: tree)
                cursor.setRange(visible)
                let matches = Array(cursor)
                let matchingEnd = clock.now
                let resolveStart = clock.now
                let context = SwiftTreeSitter.Predicate.Context(string: source)
                let resolved = matches.resolve(with: context)
                let injectionResults = hasInjection ? resolved.injections() : []
                let highlightResults = hasInjection ? [] : resolved.highlights()
                let resolveEnd = clock.now
                let rootQuery = await HighlightQueryCache.shared.query(for: language)
                var request = SyntaxViewportQuery.Requests(
                    ranges: IndexSet(integersIn: 0..<source.utf16.count), highlights: try XCTUnwrap(rootQuery)
                )
                if hasInjection {
                    request.injections = query
                    let child = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
                    let childQuery = await HighlightQueryCache.shared.query(for: child)
                    request.childQueries[try XCTUnwrap(child.grammarIndex)] = try XCTUnwrap(childQuery)
                }
                let queuedStart = clock.now
                let chosen = await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
                let queuedEnd = clock.now
                guard case .complete(let live) = chosen, live.waitingForChildren.isEmpty else {
                    return XCTFail("Expected one complete actual background viewport result")
                }
                if hasInjection {
                    XCTAssertTrue(injectionResults.contains {
                        $0.language == "swift" && $0.ranges.contains {
                            NSLocationInRange(tokenUTF16.location, $0.bytes.range)
                        }
                    })
                    let color = live.runs.last { NSLocationInRange(tokenUTF16.location, $0.range) }.flatMap {
                        SyntaxHighlightCoordinator.themeColor(for: $0.name, theme: SyntaxHighlighting.theme)
                    }
                    XCTAssertEqual(color, SyntaxHighlightCoordinator.themeColor(
                        for: "keyword.function", theme: SyntaxHighlighting.theme))
                } else {
                    let oracle = highlightResults.filter { !SyntaxHighlightCoordinator.ignoredCaptures.contains($0.name) }
                        .map { SyntaxColorSpan(range: $0.range, name: $0.name) }
                    XCTAssertEqual(live.runs, oracle)
                    XCTAssertTrue(live.runs.contains { $0.name == "constant" && $0.range == tokenUTF16 })
                    let lowercase = (source as NSString).range(of: "lower0")
                    XCTAssertFalse(live.runs.contains { $0.name == "constant" && $0.range == lowercase })
                }
                print("SYNTAX_PREDICATE_P2 \(name) run=\(run) referenceMatches=\(matches.count) results=\(live.runs.count) referenceCursorMS=\(ms(matchingStart, matchingEnd)) referenceResolveMS=\(ms(resolveStart, resolveEnd)) backgroundQueryAndPredicateMS=\(ms(queuedStart, queuedEnd))")
            }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            _ = host
        }
    }

    private func sample(_ directory: URL, file name: String, bytes: Data, token: String,
                        expected: NSColor, colored: Bool, label: String, wraps: Bool, size: Double) async throws
        -> (expectedPixels: Int, inkPixels: Int) {
        let url = directory.appending(path: name)
        try bytes.write(to: url)
        let request = clock.now
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let loaded = clock.now
        let (window, host) = mount(file, wraps: wraps, size: size)
        let viewport = clock.now
        defer {
            file.retireContent()
            window.contentView = nil
            window.close()
        }
        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
        XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
        let layoutStart = clock.now
        editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        let layoutEnd = clock.now
        editor.scheduleSyntaxViewport()
        let wanted = try resolved(expected, appearance: editor.effectiveAppearance)
        let tokenOffset = (file.text as NSString).range(of: token)
        let range = try XCTUnwrap(NSTextRange(tokenOffset, in: editor.nativeContentManager))
        var segment = CGRect.null
        editor.nativeLayoutManager.enumerateTextSegments(in: range, type: .standard, options: .rangeNotRequired) { _, rect, _, _ in
            segment = segment.union(rect.offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y))
            return true
        }
        let bounds = host.convert(segment.intersection(editor.visibleRect), from: editor)
        XCTAssertFalse(bounds.isEmpty)
        let first = try pixels(host, in: bounds, expecting: wanted)
        let firstPaint = clock.now
        XCTAssertGreaterThan(first.inkPixels, 4, "Captured glyphs, not an empty editor")
        let storage = try XCTUnwrap(editor.textStorage)
        func installedColor() -> NSColor? {
            storage.attribute(.foregroundColor, at: tokenOffset.location, effectiveRange: nil) as? NSColor
        }
        var match = installedColor() == expected
        var lastMiss = viewport
        var attempts = 1
        while colored, !match, ms(viewport, clock.now) < 8_000 {
            lastMiss = clock.now
            try await Task.sleep(for: .milliseconds(4))
            match = installedColor() == expected
            attempts += 1
        }
        let submitted = clock.now
        XCTAssertEqual(match, colored, "The actual palette must be installed at the keyword, not merely another token")
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        // Foreground edits can invalidate fragments after the viewport sample.
        // Realize this range before timing the independent offscreen draw.
        let layout = editor.nativeLayoutManager
        layout.ensureLayout(for: range)
        let layoutFragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        let rasterMS = try drawOffscreen(layoutFragment)
        print("SYNTAX_DRAW \(label) \(name) viewportLayoutMS=\(ms(layoutStart, layoutEnd)) firstNativeFragmentRasterMS=\(rasterMS)")
        print("SYNTAX_NATIVE \(label) name=\(name) bytes=\(bytes.count) wrap=\(wraps) font=\(size) readPrepare=\(ms(request, loaded)) mount=\(ms(loaded, viewport)) hostInkSample=\(ms(viewport, firstPaint)) hostInkPixels=\(first.inkPixels) samples=\(attempts) attributeLower=\(ms(viewport, lastMiss)) attributeUpper=\(ms(viewport, submitted))")
        return first
    }

    private func mount(_ file: FileTab, wraps: Bool, size: Double) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: SourceTextEditor(file: file,
            font: .monospacedSystemFont(ofSize: size, weight: .regular),
            palette: .init(text: .black, background: .white, insertionPoint: .black,
                           lineHighlight: .white, gutterText: .black),
            wrapLines: wraps, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 820, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func resolved(_ color: NSColor, appearance: NSAppearance) throws -> (Double, Double, Double) {
        var rgb: NSColor?
        appearance.performAsCurrentDrawingAppearance { rgb = color.usingColorSpace(.sRGB) }
        let value = try XCTUnwrap(rgb)
        return (value.redComponent, value.greenComponent, value.blueComponent)
    }

    private func pixels(_ view: NSView, in bounds: NSRect, expecting expected: (Double, Double, Double)) throws
        -> (expectedPixels: Int, inkPixels: Int) {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: bounds))
        view.cacheDisplay(in: bounds, to: bitmap)
        var ink = 0, matches = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.9 else { continue }
                if min(c.redComponent, c.greenComponent, c.blueComponent) < 0.7 { ink += 1 }
                if abs(c.redComponent - expected.0) < 0.08, abs(c.greenComponent - expected.1) < 0.08,
                   abs(c.blueComponent - expected.2) < 0.08 { matches += 1 }
            }
        }
        return (matches, ink)
    }

    /// Time actual native fragment drawing into a bitmap, after layout and separately from WindowServer.
    private func drawOffscreen(_ fragment: NSTextLayoutFragment) throws -> Double {
        let bounds = fragment.renderingSurfaceBounds.integral
        XCTAssertFalse(bounds.isEmpty)
        let width = Int(bounds.width), height = Int(bounds.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: -bounds.minX, y: bounds.maxY)
        context.scaleBy(x: 1, y: -1)
        let start = clock.now
        fragment.draw(at: .zero, in: context)
        let elapsed = ms(start, clock.now)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertTrue((0..<(width * height)).contains { bytes[$0 * 4] < 210 }, "Expected real TextKit glyph ink")
        return elapsed
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "Bailey-Syntax-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
        let time = start.duration(to: end).components
        return Double(time.seconds) * 1_000 + Double(time.attoseconds) / 1e15
    }
}

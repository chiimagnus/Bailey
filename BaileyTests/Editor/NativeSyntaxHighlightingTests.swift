import AppKit
import os
import SwiftUI
import SwiftTreeSitter
@_spi(Testing) import TreeSitterClient
import TreeSitterResource
import XCTest
@testable import Bailey

private actor SuspendedViewportResult {
    let entered: XCTestExpectation
    let failFirst: Bool
    private var suspended = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(entered: XCTestExpectation, failFirst: Bool = false) {
        self.entered = entered
        self.failFirst = failFirst
    }

    func evaluate(_ request: SyntaxViewportQuery.Requests,
                  _ snapshot: TreeSitterClient.Snapshot) async -> SyntaxViewportQuery.Result {
        guard !suspended else { return await SyntaxViewportQuery.evaluate(request, snapshot: snapshot) }
        suspended = true
        let result = await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
        await withCheckedContinuation {
            waiter = $0
            entered.fulfill()
        }
        return failFirst ? .incomplete : result
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}

private final class NativeSyntaxReadProbe: Sendable {
    struct Stats: Sendable {
        var reads = 0
        var farthest = 0
    }

    private final class ActiveRead: Sendable {
        let ended: XCTestExpectation
        init(_ ended: XCTestExpectation) { self.ended = ended }
        deinit { ended.fulfill() }
    }

    let stats = OSAllocatedUnfairLock(initialState: [UInt8: Stats]())
    let resume = DispatchSemaphore(value: 0)
    let entered: XCTestExpectation
    let ended: XCTestExpectation

    init(entered: XCTestExpectation, ended: XCTestExpectation) {
        self.entered = entered
        self.ended = ended
    }

    func snapshot(_ text: String) -> Parser.ReadBlock {
        let revision = text.utf8.dropFirst("let seed = ".utf8.count).first ?? 0
        let reader = Parser.utf16SnapshotReader(for: text)
        let active = revision == 49 ? ActiveRead(ended) : nil
        return { offset, point in
            let first = self.stats.withLock { stats in
                var current = stats[revision] ?? Stats()
                current.reads += 1
                current.farthest = max(current.farthest, offset)
                stats[revision] = current
                return current.reads == 1
            }
            if active != nil, first {
                self.entered.fulfill()
                _ = self.resume.wait(timeout: .now() + 10)
            }
            return withExtendedLifetime(active) { reader(offset, point) }
        }
    }
}

#if DEBUG
private final class NativeSyntaxStageLatch: Sendable {
    enum Stage: CaseIterable { case reader, parser, query, predicate, beforeNativeCommit }

    let stage: Stage
    let entered: XCTestExpectation
    let released: XCTestExpectation
    private let resume = DispatchSemaphore(value: 0)
    private let didEnter = OSAllocatedUnfairLock(initialState: false)
    private struct WeakTree: Sendable { weak var value: Tree? }
    private let queryTree = OSAllocatedUnfairLock(initialState: WeakTree())

    var hasLiveQueryTree: Bool { queryTree.withLock { $0.value != nil } }
    var hasEntered: Bool { didEnter.withLock { $0 } }

    func track(_ tree: Tree) { queryTree.withLock { $0.value = tree } }

    init(_ stage: Stage, entered: XCTestExpectation, released: XCTestExpectation) {
        self.stage = stage
        self.entered = entered
        self.released = released
    }

    func pause(_ current: Stage) {
        guard current == stage, didEnter.withLock({ value in
            guard !value else { return false }
            value = true
            return true
        }) else { return }
        XCTAssertFalse(Thread.isMainThread, "The \(stage) barrier must not freeze UI input")

        entered.fulfill()
        if resume.wait(timeout: .now() + 20) != .success {
            XCTFail("Test did not release \(stage)")
        }
    }

    func release() { resume.signal() }

    // Retained by the actual Parse.ReadBlock through C's final read or retire.
    final class ReaderLease: Sendable {
        let released: XCTestExpectation
        init(_ released: XCTestExpectation) { self.released = released }
        deinit { released.fulfill() }
    }
}
#endif

@MainActor
final class NativeSyntaxHighlightingTests: XCTestCase {
    func testKeepLastCapturePrecedenceAndMergeOnlyTouchingSameColors() {
        var coverage = IndexSet(integersIn: 1..<9)
        coverage.insert(integersIn: 11..<15)
        let captures = [
            SyntaxColorSpan(range: NSRange(0..<15), name: "root"),
            SyntaxColorSpan(range: NSRange(2..<5), name: "nested"),
            SyntaxColorSpan(range: NSRange(4..<7), name: "child"),
            SyntaxColorSpan(range: NSRange(7..<12), name: "child"),
            SyntaxColorSpan(range: NSRange(1..<15), name: "no-color"),
        ]
        let theme: [String: NSColor] = ["root": .red, "nested": .green, "child": .blue]
        let expected = [
            SyntaxForegroundRun(range: NSRange(1..<2), color: .red),
            SyntaxForegroundRun(range: NSRange(2..<4), color: .green),
            SyntaxForegroundRun(range: NSRange(4..<9), color: .blue),
            SyntaxForegroundRun(range: NSRange(11..<12), color: .blue),
            SyntaxForegroundRun(range: NSRange(12..<15), color: .red),
        ]
        XCTAssertEqual(SyntaxForegroundRun.resolve(captures, in: coverage) { theme[$0] }, expected)
        let striped = IndexSet([0, 2, 4, 6, 8, 10, 12, 14])
        let stripes: [NSColor] = [.red, .green, .blue, .blue, .blue, .blue, .red, .red]
        XCTAssertEqual(SyntaxForegroundRun.resolve(captures, in: striped) { theme[$0] },
                       zip(striped, stripes).map { .init(range: NSRange(location: $0.0, length: 1), color: $0.1) })
        XCTAssertEqual(SyntaxForegroundRun.changes(from: expected, to: expected), [])
        XCTAssertEqual(SyntaxForegroundRun.changes(from: expected, to: [
            SyntaxForegroundRun(range: NSRange(2..<4), color: .green),
            SyntaxForegroundRun(range: NSRange(4..<6), color: .blue),
            SyntaxForegroundRun(range: NSRange(6..<9), color: .magenta),
            SyntaxForegroundRun(range: NSRange(11..<12), color: .magenta),
        ]), [
            SyntaxForegroundRun(range: NSRange(1..<2), color: nil),
            SyntaxForegroundRun(range: NSRange(6..<9), color: .magenta),
            SyntaxForegroundRun(range: NSRange(11..<12), color: .magenta),
            SyntaxForegroundRun(range: NSRange(12..<15), color: nil),
        ])
    }

    func testReconcileUpdatesOnlyRequestedNativeForegroundAndPreservesOtherAttributes() throws {
        let editor = NativeCodeTextView()
        editor.string = "01234567890123456789"
        let storage = try XCTUnwrap(editor.textStorage)
        editor.setSelectedRange(NSRange(2..<5))
        let layout = editor.nativeLayoutManager
        let content = editor.nativeContentManager
        layout.ensureLayout(for: content.documentRange)
        let area = IndexSet(integersIn: 3..<12)
        let original = [SyntaxForegroundRun(range: NSRange(1..<18), color: .purple)]
        let background = try XCTUnwrap(NSTextRange(NSRange(5..<8), in: content))
        layout.addRenderingAttribute(.backgroundColor, value: NSColor.orange, for: background)
        XCTAssertTrue(SyntaxForegroundRun.apply(original, in: IndexSet(integersIn: 0..<20), to: layout))
        let desired = [
            SyntaxForegroundRun(range: NSRange(3..<6), color: .purple),
            SyntaxForegroundRun(range: NSRange(6..<8), color: .red),
            SyntaxForegroundRun(range: NSRange(9..<12), color: .blue),
        ]
        XCTAssertTrue(SyntaxForegroundRun.apply(desired, in: area, to: layout))
        XCTAssertFalse(SyntaxForegroundRun.apply(desired, in: area, to: layout),
                       "No native add/remove on unchanged colors")
        XCTAssertEqual(SyntaxForegroundRun.installed(in: area, on: layout), desired)
        XCTAssertEqual(SyntaxForegroundRun.installed(in: IndexSet(integersIn: 0..<20), on: layout), [
            SyntaxForegroundRun(range: NSRange(1..<6), color: .purple),
            SyntaxForegroundRun(range: NSRange(6..<8), color: .red),
            SyntaxForegroundRun(range: NSRange(9..<12), color: .blue),
            SyntaxForegroundRun(range: NSRange(12..<18), color: .purple),
        ])
        var seenBackground = IndexSet()
        layout.enumerateRenderingAttributes(from: background.location, reverse: false) { _, attrs, range in
            if attrs[.backgroundColor] as? NSColor == .orange,
               let offsets = Range(NSRange(range, in: content)) { seenBackground.insert(integersIn: offsets) }
            return true
        }
        XCTAssertEqual(seenBackground, IndexSet(integersIn: 5..<8))
        XCTAssertTrue(editor.textStorage === storage)
        XCTAssertEqual(editor.string, "01234567890123456789")
        XCTAssertEqual(editor.selectedRange(), NSRange(2..<5))
        XCTAssertFalse(editor.undoManager?.canUndo ?? false)
    }

    func testStandaloneMarkdownTSXHTMLAndCSSPaintRealTextKitSyntaxColors() async throws {
        let examples: [(path: String, source: String)] = [
            ("fixture.md", "# 中文标题 👋\n```swift\nfunc greeting() -> Int { return 42 }\n```\n"),
            ("fixture.tsx", "type Props = { title: string };\nexport function Card({ title }: Props) {\n    return <section className=\"card\">{title}</section>;\n}\n"),
            ("fixture.html", "<div class=\"card\">中文 👋</div>\n<script>\nconst count = 42;\n</script>\n<style>.card { color: red; }</style>\n"),
            ("fixture.css", "@media screen and (min-width: 400px) {\n    .card { color: #abcdef; font-size: 18px; }\n}\n"),
        ]
        XCTAssertNil(SyntaxHighlighting.configuration(for: "fixture.txt"),
                     "Plain text must not acquire a syntax parser")
        for example in examples {
            let mounted = try mountedPlugin(path: example.path, source: example.source)
            defer { mounted.window.close() }
            try await wait {
                mounted.editor.layoutSubtreeIfNeeded()
                var colors: Set<NSColor> = []
                mounted.editor.nativeLayoutManager.enumerateRenderingAttributes(
                    from: mounted.editor.nativeContentManager.documentRange.location,
                    reverse: false
                ) { _, attributes, _ in
                    if let color = attributes[.foregroundColor] as? NSColor {
                        colors.insert(color.usingColorSpace(.sRGB) ?? color)
                    }
                    return true
                }
                return colors.count >= 2
            }
            XCTAssertEqual(mounted.editor.string, example.source,
                           "Native syntax rendering must never modify original text: \(example.path)")
        }
    }

    func testEveryGrammarUsesKnownNativeColorsThroughIncompleteEdits() async throws {
        let examples: [(suffix: String, witness: String, capture: String, unfinished: String, body: String)] = [
            ("sh", "世界", "string", "if [ \"$name\" = ", ###"""
             name='世界 👩🏽‍💻'
             if [ -n "$name" ]; then
               report=$(printf '%s' "$name")
               cat <<'END_NOTE'
             plain heredoc data
             END_NOTE
             fi
             """###),
            ("c", "世界", "string", "int broken(int n {", ###"""
             #define DOUBLE(n) ((n) + (n))
             #if defined(DOUBLE)
             static const char *report = "世界";
             int scale(int n) { return DOUBLE(n); }
             #endif
             """###),
            ("cpp", "世界", "string", "template <typename ", ###"""
             #include <string>
             template <typename T>
             auto format(T value) -> std::string {
                 // C grammar inheritance and a C++ raw string are both tangible.
                 return R"doc(世界 👋)doc" + std::to_string(value);
             }
             """###),
            ("cs", "中文注释", "comment", "record Broken(", ###"""
             using System;
             [Obsolete]
             public class Item<T> {
             #if RELEASE
                 public string Show(T value) => $"Result: {value}";
             #else
                 // 中文注释 👋
                 public string Show(T value) => "fallback";
             #endif
             }
             """###),
            ("css", "@media", "keyword", ".partial { color: calc(", ###"""
             :root { --gap: 2rem; }
             @media screen and (min-width: 720px) {
               .card { margin: calc(var(--gap) / 2); &:hover { color: #abc; } }
             }
             """###),
            ("go", "世界", "string", "func unfinished(", ###"""
             package main

             // generic, compound result and raw string
             func show[T ~int](n T) []string {
               return []string{`世界 👋`, "ok"}
             }
             """###),
            ("html", "世界", "string", "<script>const unfinished = ", ###"""
             <section data-label="世界 &amp; 示例">
               <p>body</p>
               <script>
                 const count = 42;
               </script>
               <style>.card { color: red; }</style>
             </section>
             """###),
            ("java", "保留的 Java 注释", "comment", "class Partial <", ###"""
             import java.util.List;
             @Deprecated
             class Item<T> {
                 // 保留的 Java 注释
                 String render(List<T> names) {
                     return """
                         世界
                         """;
                 }
             }
             """###),
            ("js", "^IMG_", "string", "const late = `unfinished ${", ###"""
             import { value } from './fixture.js';
             const isImage = /^IMG_[0-9]+$/;
             export const card = ({name}) => <article data-title={name}>{`世界 ${value}`}</article>;
             """###),
            ("json", "世界", "string", "{\"incomplete\": [", ###"""
             {
               "nested": [{"label": "世界 👋", "enabled": true, "sci": -1.2e+4}],
               "escaped": "line\nquote\""
             }
             """###),
            ("md", "func", "keyword.function", "```swift\nfunc unfinished(", ###"""
             ---
             title: 世界
             ---
             # 合成标题

             ![badge](./badge.svg) · [next](./index.md)

             > Quoted paragraph

             - list

             | a | b |
             | - | - |
             | 1 | 2 |

             <div><strong>HTML</strong></div>

             ```swift
             func render() { }
             ```
             """###),
            ("php", "世界", "string", "<?php $unfinished = [", ###"""
             <article><?php if ($visible): ?>
               <p><?= "世界 👋" ?></p><script>const tag = "asset";</script>
             <?php endif; ?></article>
             """###),
            ("py", "中文 docstring", "string", "@decorator\ndef unfinished(", ###"""
             @decorator
             def format(value):
                 """A multiline
                 中文 docstring"""
                 return f"世界 {value!r}"
             """###),
            ("rb", "/asset_/", "string", "def unfinished(", ###"""
             values = [1, 2].map do |value|
               /asset_/ =~ "asset_#{value}"
               <<~REPORT
                 中文 heredoc #{value}
               REPORT
             end
             """###),
            ("rs", "世界", "string", "fn unfinished<'a>(", ###"""
             macro_rules! twice { ($n:expr) => { $n + $n }; }
             fn render<'a>(value: &'a str) -> &'a str {
                 /* outer /* inner */ comment */
                 let title = r#"世界 👋"#;
                 let _ = twice!(2);
                 value
             }
             """###),
            ("swift", "buildBlock", "method", "func unfinished(_ value:", ###"""
             #if canImport(SwiftUI)
             import SwiftUI
             @resultBuilder struct Stack {
                 static func buildBlock<T>(_ item: T) -> T { item }
             }
             protocol Renderable { var body: String { get } }
             struct Sample<T>: Renderable {
                 var body: String {
                     /* outer /* inner */ comment */
                     let raw = #"世界 \#(2)"#
                     let pattern = /asset_[[:digit:]]+/
                     return raw + String(describing: pattern)
                 }
             }
             #endif
             """###),
            ("sql", "世界", "string", "SELECT FROM (", ###"""
             -- A nested CTE uses independent quoted identifiers.
             WITH "matches" AS (SELECT '世界' AS "label" FROM messages WHERE value > 3)
             SELECT "label" FROM "matches" WHERE "label" IN (SELECT "label" FROM "matches");
             """###),
            ("toml", "世界", "string", "[unfinished.", ###"""
             app.name = "世界 👋"
             [app.render]
             font = """two
             lines"""
             [[app.targets]]
             path = "./fixture.swift"
             """###),
            ("ts", "世界", "string", "const partial = <T", ###"""
             interface Renderable<T> { a: T; }
             type Name = string;
             export function run<T>(fn: (value: T) => void, value: T) {
                 fn(value);
                 return `世界 ${value}`;
             }
             """###),
            ("tsx", "\"chip\"", "string", "const later = <span>", ###"""
             type Props<T> = { title: T };
             const identity = <T,>(value: T): T => value;
             export function Card(input: Props<string>) {
                 return <main data-title={identity(input.title)}><span className="chip">Body</span></main>;
             }
             """###),
            ("yaml", "世界", "string", "partial: [", ###"""
             defaults: &defaults
               label: "世界"
               body: |
                 line 1
                 line 2
             ---
             target:
               <<: *defaults
               enabled: true
             """###),
        ]
        var tested = Set<SyntaxLanguage>()
        for example in examples {
            let path = "fixture.\(example.suffix)"
            let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
            XCTAssertTrue(tested.insert(language).inserted, path)
            let source = example.body + "\n"
            let mounted = try mountedPlugin(path: path, source: source)
            defer {
                mounted.window.contentView = nil
                mounted.window.close()
            }
            let editor = mounted.editor
            let expected = try XCTUnwrap(SyntaxHighlighting.theme[example.capture])
            let continuous = Parser()
            try continuous.setLanguage(language.parser)

            func verify(_ exact: String) async throws {
                let token = (exact as NSString).range(of: example.witness)
                let offsets = try XCTUnwrap(Range(token), "\(path): witness missing from exact source")
                try await wait {
                    editor.layoutSubtreeIfNeeded()
                    let viewport = editor.syntaxVisibleRanges()
                    return mounted.coordinator.tsClient.currentRevision != nil
                        && viewport.isSubset(of: mounted.coordinator.valid)
                        && offsets.allSatisfy { viewport.contains($0) && self.color(editor, at: $0) == expected }
                }
                XCTAssertTrue(offsets.allSatisfy { self.color(editor, at: $0) == expected },
                              "\(path): expected actual \(example.capture) foreground at \(token)")
                let snapshot = try await mounted.coordinator.tsClient.syntaxSnapshot()
                let fresh = try XCTUnwrap(continuous.parse(exact)?.rootNode)
                XCTAssertTrue(snapshot.text.utf8.elementsEqual(exact.utf8), path)
                XCTAssertTrue(editor.string.utf8.elementsEqual(exact.utf8), path)
                XCTAssertEqual(snapshot.tree.rootNode?.sExpressionString, fresh.sExpressionString, path)
                XCTAssertEqual(snapshot.tree.rootNode?.byteRange, fresh.byteRange, path)
                XCTAssertEqual(snapshot.tree.rootNode?.pointRange, fresh.pointRange, path)
            }

            try await verify(source)
            let firstRevision = try XCTUnwrap(mounted.coordinator.tsClient.currentRevision)
            // A real CRLF edit moves the original Unicode token, and a
            // partially written construct requires recoverable native syntax.
            editor.insertText("\r\n", replacementRange: NSRange(location: 0, length: 0))
            editor.insertText(example.unfinished, replacementRange: NSRange(location: source.utf16.count + 2, length: 0))
            try await verify("\r\n" + source + example.unfinished)
            XCTAssertNotEqual(mounted.coordinator.tsClient.currentRevision, firstRevision, path)
        }
        XCTAssertEqual(tested, Set(TreeSitterLanguage.allCases.map(SyntaxLanguage.bundled) + [.tsx]))
        print("SYNTAX_NATIVE_GRAMMAR_WITNESSES grammar_count=\(tested.count) native_revisions=\(tested.count * 2)")
    }

    func testEmbeddedRequestsStayWithinRequestedRangeAndMatchFreshCaptures() async throws {
        let cases = [
            ("fixture.md", "```swift\n", "// 中文 👋 e\u{301}\nlet value = 42\n", "```\n", "fixture.swift", "//"),
            ("fixture.md", "```swift\r\n", "// 中文 👋 e\u{301}\r\nlet value = 42\r\n", "```\r\n", "fixture.swift", "//"),
            ("fixture.md", "```tsx\n", "// 中文 👋 e\u{301}\nconst view = <main/>;\n", "```\n", "fixture.tsx", "//"),
            ("fixture.html", "<script>\n", "// 中文 👋 e\u{301}\nconst value = 42;\n", "</script>\n", "fixture.js", "//"),
            ("fixture.html", "<style>\n", "/* 中文 👋 e\u{301} */\nbody { color: red; }\n", "</style>\n", "fixture.css", "/*")
        ]
        for (path, prefix, fragment, suffix, childPath, marker) in cases {
            let mounted = try mountedPlugin(path: path, source: prefix + fragment + suffix)
            defer { mounted.window.close() }
            let child = try XCTUnwrap(SyntaxHighlighting.language(for: childPath))
            let queryResult = await HighlightQueryCache.shared.query(for: child)
            let query = try XCTUnwrap(queryResult)
            let parser = Parser()
            try parser.setLanguage(child.parser)
            let tree = try XCTUnwrap(parser.parse(fragment))
            let root = try XCTUnwrap(tree.rootNode)
            let local = (fragment as NSString).range(of: marker).location
            let captures = query.execute(node: root, in: tree)
                .resolve(with: SwiftTreeSitter.Predicate.Context(string: fragment)).highlights()
            let expected = captures.filter {
                NSLocationInRange(local, $0.range) && !SyntaxHighlightCoordinator.ignoredCaptures.contains($0.name)
            }.last.flatMap { SyntaxHighlightCoordinator.themeColor(for: $0.name, theme: SyntaxHighlighting.theme) }
            XCTAssertNotNil(expected, childPath)
            let offset = prefix.utf16.count + local
            try await wait { self.color(mounted.editor, at: offset) == expected }
            let range = NSRange(location: offset, length: 2)
            let tokens = try await viewportTokens(mounted.coordinator, path: path, range: range,
                                                  child: child, query: query)
            XCTAssertTrue(tokens.waitingForChildren.isEmpty)
            XCTAssertTrue(tokens.runs.allSatisfy { NSIntersectionRange($0.range, range) == $0.range })
            let resolved = tokens.runs.last { NSLocationInRange(offset, $0.range) }
                .flatMap { SyntaxHighlightCoordinator.themeColor(for: $0.name, theme: SyntaxHighlighting.theme) }
            XCTAssertEqual(resolved, expected, childPath)
            XCTAssertEqual(Data(mounted.editor.string.utf8), Data((prefix + fragment + suffix).utf8))
        }
    }

    func testEmbeddedSameLengthEditLanguageRemovalAndUndoKeepCurrentColors() async throws {
        let source = "```swift\n// note\n```\n\n```swift\n// next\n```\n"
        let mounted = try mountedPlugin(path: "fixture.md", source: source)
        defer { mounted.window.close() }
        let first = (source as NSString).range(of: "// note").location
        let second = (source as NSString).range(of: "// next").location
        let comment = SyntaxHighlightCoordinator.themeColor(for: "comment", theme: SyntaxHighlighting.theme)
        let keyword = SyntaxHighlightCoordinator.themeColor(for: "keyword", theme: SyntaxHighlighting.theme)
        try await wait {
            self.color(mounted.editor, at: first) == comment && self.color(mounted.editor, at: second) == comment
        }
        mounted.editor.insertText("let n=1", replacementRange: NSRange(location: first, length: 7))
        try await wait {
            self.color(mounted.editor, at: first) == keyword && self.color(mounted.editor, at: second) == comment
        }
        mounted.editor.breakUndoCoalescing()
        mounted.editor.undoManager?.undo()
        try await wait { self.color(mounted.editor, at: first) == comment }
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(source.utf8))
        let language = (source as NSString).range(of: "swift")
        mounted.editor.insertText("xxxxx", replacementRange: language)
        let plain = SyntaxHighlightCoordinator.themeColor(for: "text.literal", theme: SyntaxHighlighting.theme)
        XCTAssertNotEqual(plain, comment)
        try await wait {
            self.color(mounted.editor, at: first) == plain && self.color(mounted.editor, at: second) == comment
        }
        mounted.editor.breakUndoCoalescing()
        mounted.editor.undoManager?.undo()
        try await wait { self.color(mounted.editor, at: first) == comment }
        let blockEnd = NSMaxRange((source as NSString).range(of: "```\n\n"))
        mounted.editor.insertText("// note\n\n", replacementRange: NSRange(location: 0, length: blockEnd))
        let remaining = mounted.editor.string
        let next = (remaining as NSString).range(of: "// next").location
        try await wait {
            self.color(mounted.editor, at: 0) == nil && self.color(mounted.editor, at: next) == comment
        }
        mounted.editor.breakUndoCoalescing()
        mounted.editor.undoManager?.undo()
        try await wait { self.color(mounted.editor, at: first) == comment }
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(source.utf8))
        mounted.editor.insertText("", replacementRange: NSRange(location: 0, length: mounted.editor.string.utf16.count))
        let tree = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        XCTAssertEqual(tree.rootNode?.range.length, 0)
        XCTAssertEqual(mounted.editor.string, "")
    }

    func testNativeEmbeddedTreesReuseExactRangesAndReleaseOffscreenOrRetiredLayers() async throws {
        let first = "let swiftVisible = 42 // 中文👋"
        let second = "const jsVisible = 58;"
        let tail = "let swiftTail = 93"
        let source = "# HeadA\n\n```swift\n" + first + "\n```\n\n```javascript\n" + second + "\n```\n\n"
            + String(repeating: "Markdown body without a source layer.\n\n", count: 160)
            + "```swift\n" + tail + "\n```\n"
        let mounted = try mountedPlugin(path: "fixture.md", source: source)
        let (window, editor, owner) = mounted
        defer { editor.retireNativeDocument(); window.contentView = nil; window.close() }
        let number = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(for: "number", theme: SyntaxHighlighting.theme))
        func marker(_ text: String) -> NSRange { (editor.string as NSString).range(of: text) }
        func tree(_ name: String) -> Tree? {
            let range = marker(name)
            guard range.location != NSNotFound else { return nil }
            let visible = IndexSet(integersIn: range.location..<NSMaxRange(range))
            return owner.injectionTrees.first { $0.key.intersects(visible) }?.value
        }
        func finished() -> Bool {
            editor.layoutSubtreeIfNeeded()
            let visible = editor.syntaxVisibleRanges()
            return !visible.isEmpty && visible.isSubset(of: owner.valid)
        }
        func waitForStep(_ stage: String, _ condition: () -> Bool) async throws {
            do { try await wait(condition) }
            catch {
                let clip = editor.enclosingScrollView?.contentView.bounds ?? .zero
                let visible = editor.syntaxVisibleRanges()
                XCTFail("Embedded stage \(stage): clip=\(clip), visible=\(visible), valid=\(owner.valid), layers=\(owner.injectionTrees.keys)")
                throw error
            }
        }
        try await waitForStep("initial") {
            finished() && owner.injectionTrees.count == 2
                && self.color(editor, at: marker("42").location) == number
                && self.color(editor, at: marker("58").location) == number
        }
        let swift = try XCTUnwrap(tree("swiftVisible"))
        let js = try XCTUnwrap(tree("jsVisible"))
        XCTAssertNil(tree(tail), "Opening the first viewport does not create offscreen child work")

        editor.setSelectedRange(marker("HeadA"))
        editor.insertText("HeadB", replacementRange: marker("HeadA"))
        let unrelated = try await owner.tsClient.syntaxSnapshot()
        XCTAssertTrue(unrelated.text.hasPrefix("# HeadB"))
        try await waitForStep("unrelated") { finished() && tree("swiftVisible") === swift && tree("jsVisible") === js }

        editor.insertText("99", replacementRange: marker("42"))
        let edited = try await owner.tsClient.syntaxSnapshot()
        XCTAssertTrue(edited.text.contains("swiftVisible = 99"))
        try await waitForStep("edit") {
            finished() && tree("swiftVisible") != nil && tree("swiftVisible") !== swift && tree("jsVisible") === js
                && self.color(editor, at: marker("99").location) == number
        }
        let changed = try XCTUnwrap(tree("swiftVisible"))

        editor.insertText("\n", replacementRange: NSRange(location: 0, length: 0))
        let shifted = try await owner.tsClient.syntaxSnapshot()
        XCTAssertTrue(shifted.text.hasPrefix("\n# HeadB"))
        try await waitForStep("shift") {
            finished() && tree("swiftVisible") != nil && tree("swiftVisible") !== changed
                && tree("jsVisible") != nil && tree("jsVisible") !== js
                && self.color(editor, at: marker("99").location) == number
        }
        let shiftedJS = try XCTUnwrap(tree("jsVisible"))

        let oldFenceLanguage = marker("```swift\n")
        editor.insertText("xxxxx", replacementRange: NSRange(location: oldFenceLanguage.location + 3, length: 5))
        let reclassified = try await owner.tsClient.syntaxSnapshot()
        XCTAssertTrue(reclassified.text.contains("```xxxxx\n"))
        try await waitForStep("reclassify") {
            finished() && tree("swiftVisible") == nil && tree("jsVisible") === shiftedJS
                && self.color(editor, at: marker("99").location) != number
        }

        editor.scrollRangeToVisible(marker(tail))
        try await waitForStep("tail") {
            finished() && owner.injectionTrees.count == 1 && tree(tail) != nil && tree("jsVisible") == nil
                && self.color(editor, at: marker("93").location) == number
        }
        let bytesBeforeRetirement = Data(editor.string.utf8)
        XCTAssertEqual(bytesBeforeRetirement, Data(reclassified.text.utf8))
        editor.retireNativeDocument()
        XCTAssertNil(editor.syntaxCoordinator)
        XCTAssertTrue(owner.injectionTrees.isEmpty)
        XCTAssertTrue(owner.valid.isEmpty)
    }

    func testRetiringEmbeddedEditorReleasesPendingHighlightRequests() async throws {
        weak var coordinator: SyntaxHighlightCoordinator?
        func startAndClose() async throws {
            let source = "```swift\n" + String(repeating: "// 中文 👋\nlet value = 42\n", count: 2048) + "```\n"
            let held = SuspendedViewportResult(entered: expectation(description: "Actual embedded viewport work is held"))
            defer { Task { await held.release() } }
            let mounted = try autoreleasepool {
                try mountedPlugin(path: "fixture.md", source: source, evaluate: held.evaluate)
            }
            coordinator = mounted.coordinator
            await fulfillment(of: [held.entered], timeout: 5)
            // Hold the native window after terminal retirement, then permit
            // already-evaluated colors to return from the old request.
            mounted.editor.retireNativeDocument()
            XCTAssertNil(mounted.editor.syntaxCoordinator)
            await held.release()
            mounted.window.contentView = nil
            mounted.window.close()
            XCTAssertTrue(mounted.editor.string.isEmpty)
            XCTAssertFalse(hasRenderingColor(mounted.editor))
        }
        for _ in 0..<6 {
            try await startAndClose()
            try await wait { coordinator == nil }
        }
    }

    func testResumableParserPreservesWholeTreeAndResetsAfterCancellation() throws {
        let source = String(repeating: "let café = \"👩🏽‍🚀\" // e\u{301}\r\n", count: 24_000)
        let read = Parser.utf16SnapshotReader(for: source)
        let parser = Parser()
        XCTAssertNil(parser.parseWhileActive(readBlock: read, isCancelled: { false }),
                     "An unconfigured parser is a failure, not a checkpoint to retry")
        let language = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift")).language
        try parser.setLanguage(language.parser)
        let fresh = try XCTUnwrap(parser.parse(source)?.rootNode)
        parser.timeout = 17
        var started = false
        let cancelled = parser.parseWhileActive(readBlock: { offset, point in
            started = true
            return read(offset, point)
        }, isCancelled: { started })
        XCTAssertTrue(started)
        XCTAssertNil(cancelled, "Do not publish a partial tree after reading has begun")
        let resumed = try XCTUnwrap(parser.parseWhileActive(readBlock: read,
                                                            isCancelled: { false })?.rootNode)
        XCTAssertEqual(resumed.range, fresh.range)
        XCTAssertEqual(resumed.pointRange, fresh.pointRange)
        XCTAssertEqual(resumed.sExpressionString, fresh.sExpressionString)
        let malformed = "func unfinished("
        let errorTree = try XCTUnwrap(parser.parseWhileActive(readBlock: Parser.utf16SnapshotReader(for: malformed),
                                                              isCancelled: { false })?.rootNode)
        XCTAssertTrue(errorTree.hasError, "Incomplete source is a valid parse, not a failure to retry")
        XCTAssertEqual(NSMaxRange(errorTree.range), malformed.utf16.count)
        XCTAssertEqual(parser.timeout, 17, "Restore the reusable parser's original configuration")
    }

    func testNativeEditsCoalesceRealParserReadsAndCloseDropsPendingInput() async throws {
        let prefix = "let seed = "
        let body = "\n" + String(repeating: "let item = \"中文👋\"\r\n", count: 24_000)
        let original = prefix + "0" + body
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))

        for close in [false, true] {
            let probe = NativeSyntaxReadProbe(
                entered: expectation(description: "Obsolete revision starts a real native read"),
                ended: expectation(description: "Native reader and snapshot were released")
            )
            defer { probe.resume.signal() }
            let editor = NativeCodeTextView()
            editor.string = original
            let root = TreeSitterClient(language: Language(language: language.parser), read: probe.snapshot)
            root.replaceContent(original)
            editor.updateSyntaxHighlighting(for: "fixture.swift", preparation: SyntaxSourcePreparation(root: root))
            defer { editor.retireNativeDocument() }
            XCTAssertTrue(editor.syntaxCoordinator?.tsClient === root)
            let oldTree = try await root.syntaxSnapshot().tree
            let untouched = try XCTUnwrap(oldTree.rootNode).sExpressionString

            // Replacing the entire native range gives the first revision real
            // grammar work. Subsequent physical edits are exact, small steps.
            editor.insertText(prefix + "1" + body,
                              replacementRange: NSRange(location: 0, length: original.utf16.count))
            await fulfillment(of: [probe.entered], timeout: 5)
            let sibling = NativeCodeTextView()
            defer { sibling.retireNativeDocument() }
            sibling.string = "func independent() {}"
            sibling.updateSyntaxHighlighting(for: "sibling.swift")
            let siblingOwner = try XCTUnwrap(sibling.syntaxCoordinator?.tsClient)
            let siblingTree = try await siblingOwner.syntaxSnapshot().tree
            XCTAssertEqual(siblingTree.rootNode?.range.length, sibling.string.utf16.count,
                           "Another source owner progresses while the first native parser is occupied")
            let offset = prefix.utf16.count
            for revision in 2...8 {
                editor.insertText(String(revision), replacementRange: NSRange(location: offset, length: 1))
            }
            XCTAssertEqual(probe.stats.withLock { $0.keys.sorted() }, [48, 49])
            XCTAssertEqual(try XCTUnwrap(oldTree.rootNode).sExpressionString, untouched,
                           "A separately owned read snapshot must not be interpolated by native edits.")
            if close {
                editor.retireNativeDocument()
                XCTAssertNil(editor.syntaxCoordinator)
                XCTAssertTrue(editor.string.isEmpty)
            }
            let start = ContinuousClock.now
            probe.resume.signal()
            await fulfillment(of: [probe.ended], timeout: 10)
            let readerReleased = start.duration(to: .now).components
            let readerMS = Double(readerReleased.seconds) * 1000 + Double(readerReleased.attoseconds) / 1e15
            var latestMS: Double?
            if close {
                do {
                    _ = try await root.syntaxSnapshot().tree
                    XCTFail("A retained old owner supplied syntax after close")
                } catch TreeSitterClientError.staleContent {}
            } else {
                let newest = try await root.syntaxSnapshot().tree
                let latestPublished = start.duration(to: .now).components
                latestMS = Double(latestPublished.seconds) * 1000 + Double(latestPublished.attoseconds) / 1e15
                let visible = prefix + "8" + body
                let oracle = Parser()
                try oracle.setLanguage(language.parser)
                let expected = try XCTUnwrap(oracle.parse(visible)?.rootNode)
                XCTAssertEqual(newest.rootNode?.sExpressionString, expected.sExpressionString)
                XCTAssertEqual(newest.rootNode?.pointRange, expected.pointRange)
                XCTAssertEqual(Data(editor.string.utf8), Data(visible.utf8))
            }
            let reads = probe.stats.withLock { $0 }
            XCTAssertEqual(reads.keys.sorted(), close ? [48, 49] : [48, 49, 56])
            let aborted = try XCTUnwrap(reads[49])
            XCTAssertLessThan(aborted.farthest, original.utf16.count * 2,
                              "Actual obsolete C work must stop before EOF, not just drop its result")
            print("P2_LATEST closed=\(close) revisions=\(reads.keys.sorted()) reads=\(aborted.reads) obsolete_farthest=\(aborted.farthest) utf16_units=\(original.utf16.count) reader_released_by_ms=\(readerMS) latest_snapshot_by_ms=\(latestMS.map { String($0) } ?? "none")")
        }
    }

    func testOrdinaryNativeEditsPublishCompleteRootsWithoutBlockingInput() async throws {
        let source = (0..<382).map { "let value\($0) = 1 // 中文 👋\r\n" }.joined()
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let root = SyntaxSourcePreparation(language: language, text: source)
        let editor = NativeCodeTextView()
        editor.string = source
        editor.updateSyntaxHighlighting(for: "fixture.swift", preparation: root)
        defer { editor.retireNativeDocument() }
        _ = try await root.root.syntaxSnapshot().tree
        let text = source as NSString
        let offsets = [0, 190, 381].map {
            text.range(of: "value\($0) = 1").location + "value\($0) = ".utf16.count
        }
        func milliseconds(_ duration: Duration) -> Double {
            let elapsed = duration.components
            return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        }
        var inputMS: [Double] = []
        var settledMS: [Double] = []
        let limit = ProcessInfo.processInfo.environment["BAILEY_SYNTAX_BASELINE"] == "1" ? 60 : 12
        for sample in 0..<limit {
            let range = NSRange(location: offsets[sample % offsets.count], length: 1)
            let replacement = sample.isMultiple(of: 2) ? "7" : "1"
            let started = ContinuousClock.now
            editor.insertText(replacement, replacementRange: range)
            let returned = ContinuousClock.now
            let tree = try await root.root.syntaxSnapshot().tree
            settledMS.append(milliseconds(returned.duration(to: .now)))
            inputMS.append(milliseconds(started.duration(to: returned)))
            XCTAssertEqual(tree.rootNode?.range.length, source.utf16.count)
        }
        let latest = try await root.root.syntaxSnapshot().tree
        let oracle = Parser()
        try oracle.setLanguage(language.parser)
        XCTAssertEqual(latest.rootNode?.sExpressionString, oracle.parse(editor.string)?.rootNode?.sExpressionString)
        func p95(_ values: [Double]) -> Double { values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1] }
        print("P2_ORDINARY_NATIVE samples=\(limit) input_p95_ms=\(p95(inputMS)) accepted_root_p95_ms=\(p95(settledMS))")
        if limit == 60 {
            XCTAssertLessThanOrEqual(p95(settledMS), 8,
                "The isolated Release baseline includes scheduling, editable native input and a separate accepted tree copy")
        }
    }

    func testClosingFirstEditorDoesNotPreventSecondEditorAndDiffColors() async throws {
        let source = "package main\n// shared 中文 👋\nfunc main() {}\n"
        func openThenClose() async throws {
            let first = try mountedPlugin(path: "first.go", source: source)
            await Task.yield()
            first.window.contentView = nil
            first.window.close()
        }
        try await openThenClose()
        let second = try mountedPlugin(path: "second.go", source: source)
        defer { second.window.close() }
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "second.go"))
        let comment = (source as NSString).range(of: "// shared").location
        let expected = SyntaxHighlightCoordinator.themeColor(for: "comment", theme: SyntaxHighlighting.theme)
        XCTAssertNotNil(expected)
        try await wait { self.color(second.editor, at: comment) == expected }
        let context = SyntaxReadOnlySource(text: source, language: language)
        let coverage = IndexSet(integersIn: 0..<source.utf16.count)
        let captures = await context.captures(in: coverage)
        let colors = SyntaxForegroundRun.resolve(try XCTUnwrap(captures), in: coverage) {
            SyntaxHighlightCoordinator.themeColor(for: $0, theme: SyntaxHighlighting.theme)
        }
        XCTAssertTrue(colors.contains { NSLocationInRange(comment, $0.range) && $0.color == expected })
    }

    func testThemeCapturesMatchBundledPaletteAcrossAppearances() throws {
        let bundle = Bundle.main
        let names = ["plain", "boolean", "comment", "constructor", "function.call", "include",
                     "keyword", "keyword.function", "keyword.return", "method", "number", "operator",
                     "parameter", "punctuation.special", "string", "text.literal", "text.title",
                     "type", "variable.builtin", "variable"]
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                for token in names {
                    let expected = NSColor(named: "neon.plugin.default/\(token)", bundle: bundle)
                    let actual = SyntaxHighlightCoordinator.themeColor(for: token, theme: SyntaxHighlighting.theme)
                    XCTAssertNotNil(expected, "\(name.rawValue) \(token)")
                    XCTAssertEqual(actual?.usingColorSpace(.deviceRGB), expected?.usingColorSpace(.deviceRGB))
                }
                for (capture, token) in [("tag", "constructor"), ("attribute", "method"),
                                         ("variable.parameter", "variable"), ("unknown.capture", "plain")] {
                    XCTAssertEqual(
                        SyntaxHighlightCoordinator.themeColor(for: capture, theme: SyntaxHighlighting.theme)?
                            .usingColorSpace(.deviceRGB),
                        NSColor(named: "neon.plugin.default/\(token)", bundle: bundle)?.usingColorSpace(.deviceRGB)
                    )
                }
            }
        }
    }

    func testClosingEditorDuringQueuedParsingReleasesItsContent() async throws {
        weak var editor: NativeCodeTextView?
        weak var coordinator: SyntaxHighlightCoordinator?
        try autoreleasepool {
            let mounted = try mountedPlugin()
            editor = mounted.editor
            coordinator = mounted.coordinator
            for iteration in 0..<8 {
                mounted.editor.insertText("// \(iteration) 中文 👋\n",
                                          replacementRange: NSRange(location: 0, length: 0))
            }
            mounted.editor.insertText(String(repeating: "// pasted\n", count: 4096),
                                      replacementRange: NSRange(location: 0, length: 0))
            mounted.window.contentView = nil
            mounted.window.close()
        }
        try await wait { editor == nil && coordinator == nil }
    }

    func testQueuedSemanticEditAndEarlierInsertionRecolorCurrentViewport() async throws {
        let prefix = "/*\n" + String(repeating: String(repeating: "a", count: 64) + "\n", count: 16384) + "*/\n"
        let source = prefix + "func target() {}\n"
        let mounted = try mountedPlugin(source: source)
        defer { mounted.window.close() }
        _ = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        let oldName = (source as NSString).range(of: "target").location
        mounted.editor.scrollRangeToVisible(NSRange(location: oldName, length: 6))
        let declarationColor = SyntaxHighlightCoordinator.themeColor(for: "method", theme: SyntaxHighlighting.theme)
        try await wait {
            guard let viewport = mounted.editor.nativeLayoutManager.textViewportLayoutController.viewportRange else { return false }
            return NSLocationInRange(oldName, NSRange(viewport, in: mounted.editor.nativeContentManager))
                && self.color(mounted.editor, at: oldName) == declarationColor
        }
        mounted.editor.insertText("", replacementRange: NSRange(location: prefix.utf16.count, length: 5))
        let inserted = String(repeating: "a", count: 8192)
        mounted.editor.insertText(inserted, replacementRange: NSRange(location: 100, length: 0))
        let text = mounted.editor.string
        let currentName = (text as NSString).range(of: "target").location
        let tree = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        let fresh = try XCTUnwrap(parser.parse(text)?.rootNode)
        XCTAssertEqual(tree.rootNode?.sExpressionString, fresh.sExpressionString)
        XCTAssertEqual(tree.rootNode?.range, fresh.range)

        let tokens = try await viewportTokens(mounted.coordinator, path: "fixture.swift",
                                              range: NSRange(location: currentName, length: 6))
        let expected = tokens.runs.last { NSLocationInRange(currentName, $0.range) }.flatMap {
            SyntaxHighlightCoordinator.themeColor(for: $0.name, theme: plugin.theme)
        }
        XCTAssertEqual(expected, SyntaxHighlightCoordinator.themeColor(for: "function.call", theme: plugin.theme))
        XCTAssertNotEqual(expected, declarationColor)
        do {
            try await wait { self.color(mounted.editor, at: currentName) == expected }
        } catch {
            XCTFail("Current tree/provider resolve the new call, but viewport color is \(String(describing: self.color(mounted.editor, at: currentName))); expected \(String(describing: expected))")
        }
    }

    func testParserReadsAcrossUTF16ChunkBoundariesAndEditShift() async throws {
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        for prefixLength in [1022, 1023, 2047] {
            for boundary in ["👋", "e\u{301}", "\r\n", "👨‍👩‍👧‍👦"] {
                let source = "//" + String(repeating: "a", count: prefixLength - 2)
                    + boundary + "\nlet value = \"完整\"\n"
                let mounted = try mountedPlugin(source: source)
                defer { mounted.window.close() }
                for insertion in ["", " "] {
                    if !insertion.isEmpty {
                        mounted.editor.insertText(insertion, replacementRange: NSRange(location: 0, length: 0))
                    }
                    let text = insertion + source
                    let actualText = mounted.editor.string
                    XCTAssertEqual(Data(actualText.utf8), Data(text.utf8))
                    for snapshot in [text, actualText] {
                        let expectedBytes = try XCTUnwrap(snapshot.data(using: .utf16LittleEndian))
                        let reader = Parser.readFunction(for: snapshot)
                        var bytes = Data()
                        while let chunk = reader(bytes.count, .zero), !chunk.isEmpty {
                            bytes.append(chunk)
                            if bytes.count > expectedBytes.count { break }
                        }
                        XCTAssertEqual(bytes, expectedBytes, "\(prefixLength) \(boundary.debugDescription)")
                    }
                    let actual = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
                    let expected = try XCTUnwrap(parser.parse(text)?.rootNode)
                    XCTAssertEqual(actual.rootNode?.range, expected.range, "\(prefixLength) \(boundary.debugDescription) \(insertion.debugDescription)")
                    XCTAssertEqual(actual.rootNode?.pointRange, expected.pointRange)
                    XCTAssertEqual(actual.rootNode?.sExpressionString, expected.sExpressionString)
                    guard actual.rootNode?.range == expected.range else { continue }
                    let keyword = (text as NSString).range(of: "let").location
                    try await wait {
                        self.color(mounted.editor, at: keyword)
                            == SyntaxHighlightCoordinator.themeColor(for: "keyword", theme: plugin.theme)
                    }
                }
            }
        }
    }

    func testFourSizeRealFileTabHighlightedInputAndParserBudget() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-audit-editor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for rows in [382, 1_000, 10_000, 100_000] {
            // Preserve T1's mixed length, blank row, Unicode and long-row fixture.
            let lines = (0..<rows).map { row in
                switch row % 5 {
                case 0: "struct Item\(row) {"
                case 1: "    let title = \"中文 👋 e\u{301}\" // a fairly realistic code line"
                case 2: "    let value = 1234567890 // " + String(repeating: "wide", count: row % 31)
                case 3: "}"
                default: ""
                }
            }
            let source = lines.joined(separator: "\n")
            let midpointRow = (rows / 2) / 5 * 5
            let midpoint = (source as NSString).range(of: "struct Item\(midpointRow) {").location
            XCTAssertNotEqual(midpoint, NSNotFound)
            for wraps in [false, true] {
                let url = directory.appendingPathComponent("fixture-\(rows)-\(wraps).swift")
                try Data(source.utf8).write(to: url)
                let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                                   workspaceIdentity: nil)
                try await file.waitForText()
                file.autoSaveSuspendedForClose = true
                let host = NSHostingView(rootView: SourceTextEditor(
                    file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                    palette: .theme(dark: true), wrapLines: wraps, isFocused: false
                ))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                window.orderFront(nil)
                let deadline = Date().addingTimeInterval(12)
                while file.editorView == nil, Date() < deadline {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
                let syntax = try XCTUnwrap(editor.syntaxCoordinator)
                let initialTree = try await syntax.tsClient.syntaxSnapshot().tree
                XCTAssertEqual(initialTree.rootNode?.range.length, source.utf16.count)
                for (label, offset) in [("head", 0), ("middle", midpoint), ("tail", source.utf16.count)] {
                    editor.scrollRangeToVisible(NSRange(location: offset, length: 0))
                    host.layoutSubtreeIfNeeded()
                    var costs: [Double] = []
                    for _ in 0..<30 {
                        let started = CFAbsoluteTimeGetCurrent()
                        editor.insertText("X", replacementRange: NSRange(location: offset, length: 0))
                        costs.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                        editor.insertText("", replacementRange: NSRange(location: offset, length: 1))
                    }
                    XCTAssertEqual(editor.string, source, "\(rows) rows \(wraps) \(label)")
                    XCTAssertEqual(file.text, source, "Real FileTab must match the native buffer")
                    costs.sort()
                    print("AUDIT_P1_HIGHLIGHT_INPUT rows=\(rows) wraps=\(wraps) position=\(label) median=\(costs[15]) p95=\(costs[28]) worst=\(costs[29])")
                    if rows == 100_000 {
                        XCTAssertLessThanOrEqual(costs[15], 16, "Real highlighted input median must meet P1 budget")
                        XCTAssertLessThanOrEqual(costs[28], 32, "Real highlighted input p95 must meet P1 budget")
                    }
                }
                let currentTree = try await syntax.tsClient.syntaxSnapshot().tree
                XCTAssertEqual(currentTree.rootNode?.range.length, source.utf16.count)
                XCTAssertFalse(file.isDirty)
            }
        }
    }

    private func mountedPlugin(
        path: String = "fixture.swift", source: String = "let value = Capitalized.method()\n",
        evaluate: @escaping SyntaxViewportQuery.Evaluation = SyntaxViewportQuery.evaluate
    ) throws -> (window: NSWindow, editor: NativeCodeTextView, coordinator: SyntaxHighlightCoordinator) {
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: path))
        let storage = NSTextContentStorage()
        storage.textStorage = NSTextStorage()
        let editor = NativeCodeTextView(contentStorage: storage, evaluateSyntaxViewport: evaluate)
        editor.string = source
        editor.installSyntaxHighlighting(plugin)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        scroll.contentView = NativeCodeClipView()
        editor.frame = scroll.bounds
        scroll.documentView = editor
        let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 800, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.orderBack(nil)
        return (window, editor, try XCTUnwrap(editor.syntaxCoordinator))
    }

    private func viewportTokens(
        _ coordinator: SyntaxHighlightCoordinator, path: String, range: NSRange,
        child: SyntaxLanguage? = nil, query: SwiftTreeSitter.Query? = nil
    ) async throws -> SyntaxViewportTokens {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
        let cache = HighlightQueryCache.shared
        let rootQuery = await cache.query(for: language)
        var request = SyntaxViewportQuery.Requests(
            ranges: IndexSet(integersIn: range.location..<NSMaxRange(range)),
            highlights: try XCTUnwrap(rootQuery)
        )
        if language.injectionResource != nil {
            request.injections = await cache.query(for: language, kind: .injections)
        }
        if let index = child?.grammarIndex, let query { request.childQueries[index] = query }
        let snapshot = try await coordinator.tsClient.syntaxSnapshot()
        guard case .complete(let tokens) = await SyntaxViewportQuery.evaluate(request, snapshot: snapshot) else {
            throw TreeSitterClientError.stateInvalid
        }
        return tokens
    }

    private func hasRenderingColor(_ editor: NativeCodeTextView) -> Bool {
        var colored = false
        editor.layoutSubtreeIfNeeded()
        editor.nativeLayoutManager.enumerateRenderingAttributes(
            from: editor.nativeContentManager.documentRange.location, reverse: false
        ) { _, attributes, _ in
            colored = attributes[.foregroundColor] != nil
            return !colored
        }
        return colored
    }

    private func color(_ editor: NativeCodeTextView, at offset: Int) -> NSColor? {
        var found: NSColor?
        editor.layoutSubtreeIfNeeded()
        editor.nativeLayoutManager.enumerateRenderingAttributes(
            from: editor.nativeContentManager.documentRange.location, reverse: false
        ) { _, attributes, range in
            if NSLocationInRange(offset, NSRange(range, in: editor.nativeContentManager)) {
                found = attributes[.foregroundColor] as? NSColor
                return false
            }
            return true
        }
        return found
    }

    // These fixtures use the actual SourceTextEditor in its dark palette,
    // with ordinary native paragraphs. Standalone and Diff coverage above
    // continues to inspect its TextKit rendering attributes directly.
    private func sourceColor(_ editor: NativeCodeTextView, at offset: Int) -> NSColor? {
        guard let storage = editor.textStorage, (0..<storage.length).contains(offset),
              let color = storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor,
              color != EditorPalette.theme(dark: true).text else { return nil }
        return color
    }

    func testOldQuerySuccessCannotPublishAgainstNewNativeEdit() async throws {
        try await checkOldViewportResult(failure: false)
    }

    func testCompositionFinalReplacementKeepsParserAndCurrentColors() async throws {
        let source = "// comment 中文 👋\nlet value = 42\n"
        let mounted = try mountedPlugin(source: source)
        defer { mounted.window.close() }
        try await wait { self.hasRenderingColor(mounted.editor) }
        let replaced = (source as NSString).range(of: "value")
        mounted.editor.setMarkedText("café", selectedRange: NSRange(location: 4, length: 0),
                                     replacementRange: replaced)
        mounted.editor.setMarkedText("cafe\u{301}", selectedRange: NSRange(location: 5, length: 0),
                                     replacementRange: NSRange(location: NSNotFound, length: 0))
        mounted.editor.insertText("新值", replacementRange: mounted.editor.markedRange())
        let expected = source.replacingOccurrences(of: "value", with: "新值")
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(expected.utf8))
        let actual = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        let fresh = try XCTUnwrap(parser.parse(expected)?.rootNode)
        XCTAssertEqual(actual.rootNode?.sExpressionString, fresh.sExpressionString)
        XCTAssertEqual(actual.rootNode?.range, fresh.range)
        XCTAssertEqual(actual.rootNode?.pointRange, fresh.pointRange)
        let keyword = (expected as NSString).range(of: "let").location
        try await wait {
            self.color(mounted.editor, at: 0) == SyntaxHighlightCoordinator.themeColor(for: "comment", theme: plugin.theme)
                && self.color(mounted.editor, at: keyword) == SyntaxHighlightCoordinator.themeColor(for: "keyword", theme: plugin.theme)
        }
    }

    func testOldQueryFailureCannotBlockNewNativeEdit() async throws {
        try await checkOldViewportResult(failure: true)
    }

    private func checkOldViewportResult(failure: Bool) async throws {
        let gate = SuspendedViewportResult(
            entered: expectation(description: "Older actual cursor completed but has not delivered"),
            failFirst: failure
        )
        defer { Task { await gate.release() } }
        let mounted = try mountedPlugin(evaluate: gate.evaluate)
        defer { mounted.window.close() }
        await fulfillment(of: [gate.entered], timeout: 5)
        mounted.editor.insertText("// current\n", replacementRange: NSRange(location: 0, length: 0))
        _ = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        await gate.release()
        try await wait {
            self.color(mounted.editor, at: 0)
                == SyntaxHighlightCoordinator.themeColor(for: "comment", theme: SyntaxHighlighting.theme)
        }
        XCTAssertTrue(mounted.coordinator.valid.contains(0))
        XCTAssertTrue(mounted.editor.string.hasPrefix("// current\n"))
    }

    func testMissingEmbeddedQueryIsNotReportedAsFinalCoverage() async throws {
        let source = "```swift\n// embedded 中文 👋\nlet value = 42\n```\n"
        let mounted = try mountedPlugin(path: "fixture.md", source: source)
        defer { mounted.window.close() }
        let comment = (source as NSString).range(of: "// embedded")
        let child = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let index = try XCTUnwrap(child.grammarIndex)
        let partial = try await viewportTokens(mounted.coordinator, path: "fixture.md", range: comment)
        XCTAssertTrue(partial.waitingForChildren[index]?.contains(comment.location) == true)
        let expected = SyntaxHighlightCoordinator.themeColor(for: "comment", theme: SyntaxHighlighting.theme)
        try await wait { self.color(mounted.editor, at: comment.location) == expected }
        XCTAssertTrue(mounted.coordinator.valid.contains(comment.location))
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(source.utf8))
    }

    func testOlderEmbeddedViewportCannotOverwriteNativeEditAndUndo() async throws {
        let source = "```swift\n// embedded 中文 👋\nlet value = 42\n```\n"
        let gate = SuspendedViewportResult(entered: expectation(description: "Older injected viewport result"))
        defer { Task { await gate.release() } }
        let mounted = try mountedPlugin(path: "fixture.md", source: source, evaluate: gate.evaluate)
        defer { mounted.window.close() }
        let commentOffset = (source as NSString).range(of: "// embedded").location
        let expected = SyntaxHighlightCoordinator.themeColor(for: "comment", theme: SyntaxHighlighting.theme)
        await fulfillment(of: [gate.entered], timeout: 5)
        let insertion = "prefix 中文 👋\n\n"
        mounted.editor.insertText(insertion, replacementRange: NSRange(location: 0, length: 0))
        _ = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        await gate.release()
        try await wait { self.color(mounted.editor, at: commentOffset + insertion.utf16.count) == expected }
        mounted.editor.breakUndoCoalescing()
        mounted.editor.undoManager?.undo()
        _ = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        try await wait { self.color(mounted.editor, at: commentOffset) == expected }
        XCTAssertEqual(mounted.editor.string, source)
        mounted.editor.undoManager?.redo()
        _ = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        try await wait { self.color(mounted.editor, at: commentOffset + insertion.utf16.count) == expected }
        XCTAssertEqual(mounted.editor.string, insertion + source)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { throw WorkspaceError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testRealPluginTailDeleteAllDeleteAndQueuedEditsMatchFreshParserAndColors() async throws {
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
        let editor = NativeCodeTextView()
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.string = "// 中文 👋\r\nlet value = 42\n"
        editor.installSyntaxHighlighting(plugin)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        editor.frame = scroll.bounds
        scroll.documentView = editor
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        window.orderFront(nil)
        let coordinator = try XCTUnwrap(editor.syntaxCoordinator)
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        func checkTree() async throws {
            let source = editor.string
            let actual = try await coordinator.tsClient.syntaxSnapshot().tree
            let expected = try XCTUnwrap(parser.parse(source)?.rootNode)
            XCTAssertEqual(actual.rootNode?.sExpressionString, expected.sExpressionString)
            XCTAssertEqual(actual.rootNode?.range, expected.range)
            XCTAssertEqual(actual.rootNode?.pointRange, expected.pointRange)
        }
        try await checkTree()
        editor.insertText("// prepended\n", replacementRange: NSRange(location: 0, length: 0))
        try await checkTree()
        let length = editor.string.utf16.count
        editor.insertText("", replacementRange: NSRange(location: length - 8, length: 8))
        try await checkTree()
        editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await checkTree()
        for iteration in 0..<8 {
            editor.insertText("// \(iteration) " + String(repeating: "a", count: 2048) + "\r\n",
                              replacementRange: NSRange(location: 0, length: 0))
        }
        let final = "// final 中文 👋\nlet value = 42\n"
        editor.insertText(final, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await checkTree()
        let keyword = (final as NSString).range(of: "let").location
        func color(at offset: Int) -> NSColor? {
            var found: NSColor?
            editor.nativeLayoutManager.enumerateRenderingAttributes(
                from: editor.nativeContentManager.documentRange.location, reverse: false
            ) { _, attributes, range in
                if NSLocationInRange(offset, NSRange(range, in: editor.nativeContentManager)) {
                    found = attributes[.foregroundColor] as? NSColor
                    return false
                }
                return true
            }
            return found
        }
        try await wait {
            scroll.layoutSubtreeIfNeeded()
            editor.layoutSubtreeIfNeeded()
            return color(at: 0) == SyntaxHighlightCoordinator.themeColor(for: "comment", theme: plugin.theme)
                && color(at: keyword) == SyntaxHighlightCoordinator.themeColor(for: "keyword", theme: plugin.theme)
        }
        XCTAssertEqual(editor.string, final)
    }

    func testPluginColorsPreserveTextFontCleanStateAndUndo() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".swift")
        let source = "// comment 中文 👋\nlet value = 42\n"
        try Data(source.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let font = NSFont.monospacedSystemFont(ofSize: 19, weight: .regular)
        let host = NSHostingView(rootView: SourceTextEditor(file: file, font: font,
            palette: .theme(dark: true), wrapLines: false, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        let keyword = (source as NSString).range(of: "let").location
        let commentColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(for: "comment", theme: SyntaxHighlighting.theme))
        let keywordColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(for: "keyword", theme: SyntaxHighlighting.theme))
        XCTAssertNotEqual(commentColor, keywordColor)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.sourceColor(editor, at: 0) == commentColor
                && self.sourceColor(editor, at: keyword) == keywordColor
        }
        XCTAssertEqual(editor.font, font)
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(file.text, source)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(editor.undoManager?.canUndo ?? false)
        let changedFont = NSFont.monospacedSystemFont(ofSize: 25, weight: .regular)
        host.rootView = SourceTextEditor(file: file, font: changedFont,
            palette: .theme(dark: true), wrapLines: false, isFocused: false)
        try await wait { host.layoutSubtreeIfNeeded(); return editor.font == changedFont }
        let document = try XCTUnwrap(editor.nativeContentManager.attributedString(in: nil))
        document.enumerateAttribute(.font, in: NSRange(location: 0, length: document.length)) { value, _, _ in
            XCTAssertEqual(value as? NSFont, changedFont)
        }
        XCTAssertEqual(editor.string, source)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(editor.undoManager?.canUndo ?? false)
    }

    func testSelectedCompositionFlowsIntoActualFileBytesAndUndo() async throws {
        for finishWithInsert in [false, true] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("source.swift")
            let source = "before 👋after\r\n"
            try Data(source.utf8).write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            let host = NSHostingView(rootView: SourceTextEditor(file: file,
                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                palette: .theme(dark: true), wrapLines: false, isFocused: false))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 450),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
            let selection = (source as NSString).range(of: "after")
            editor.setSelectedRange(selection)
            editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
            if finishWithInsert {
                editor.insertText("完成", replacementRange: .notFound)
            } else {
                editor.unmarkText()
            }
            let expected = source.replacingOccurrences(of: "after", with: finishWithInsert ? "完成" : "中文")
            XCTAssertEqual(Data(file.text.utf8), Data(expected.utf8))
            XCTAssertTrue(file.isDirty)
            await file.save()
            XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
            XCTAssertFalse(file.isDirty)
            editor.undoManager?.undo()
            XCTAssertEqual(Data(file.text.utf8), Data(source.utf8))
            XCTAssertTrue(file.isDirty)
            await file.save()
            XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
            XCTAssertFalse(file.isDirty)
        }
    }

    func testRepeatedGrammarSwitchReleasesPriorCoordinators() async throws {
        let editor = FocusReportingTextView()
        editor.string = "# Heading\n```swift\nlet value = 42\n```\n"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = editor
        window.orderFront(nil)
        editor.updateSyntaxHighlighting(for: "before.swift")
        do {
            let first = try XCTUnwrap(editor.syntaxCoordinator)
            editor.updateSyntaxHighlighting(for: "same.swift")
            XCTAssertTrue(editor.syntaxCoordinator === first)
        }
        for index in 0..<24 {
            weak var previous = editor.syntaxCoordinator
            let path = ["file.md", "file.html", "file.txt", "file.swift"][index % 4]
            editor.updateSyntaxHighlighting(for: path)
            try await wait { previous == nil }
            if path.hasSuffix(".txt") {
                XCTAssertNil(editor.syntaxCoordinator)
            } else {
                XCTAssertNotNil(editor.syntaxCoordinator)
            }
        }
        XCTAssertEqual(editor.string, "# Heading\n```swift\nlet value = 42\n```\n")
    }

    func testUnmountedSourceEditorReleasesParserAndRestoresCurrentSyntaxWithoutReplacingDocument() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("source.swift")
        let renamed = folder.appendingPathComponent("source.md")
        let source = "# Heading\n\nlet value = 42\n"
        try Data(source.utf8).write(to: original)
        let file = FileTab(path: original.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        func sourceView() -> AnyView {
            AnyView(SourceTextEditor(file: file, font: font,
                palette: .theme(dark: true), wrapLines: false, isFocused: false))
        }
        let host = NSHostingView(rootView: sourceView())
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            file.retireNativeEditor()
            window.contentView = nil
            window.close()
        }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        let storage = file.nativeTextStorage
        let undo = try XCTUnwrap(editor.undoManager)
        let keyword = (source as NSString).range(of: "let").location
        let keywordColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: "keyword", theme: SyntaxHighlighting.theme))
        try await wait { self.sourceColor(editor, at: keyword) == keywordColor }

        weak var parked = editor.syntaxCoordinator
        host.rootView = AnyView(Color.clear)
        try await wait { host.layoutSubtreeIfNeeded(); return file.editorView == nil }
        XCTAssertNil(editor.syntaxCoordinator, "An unmounted source must not retain a full parser")
        try await wait { parked == nil }
        XCTAssertTrue(editor.textStorage === storage)
        XCTAssertTrue(editor.undoManager === undo)

        host.rootView = sourceView()
        try await wait {
            host.layoutSubtreeIfNeeded()
            return file.editorView === scroll && editor.syntaxCoordinator != nil
        }
        XCTAssertTrue(scroll.documentView === editor)
        XCTAssertEqual(editor.string, source)
        try await wait { self.sourceColor(editor, at: keyword) == keywordColor }

        // A hidden ancestor (e.g. a retained Diff pane) is also offscreen.
        weak var hidden = editor.syntaxCoordinator
        scroll.isHidden = true
        XCTAssertTrue(editor.isHiddenOrHasHiddenAncestor)
        try await wait { editor.syntaxCoordinator == nil && hidden == nil }
        XCTAssertTrue(editor.textStorage === storage)
        scroll.isHidden = false
        try await wait {
            editor.syntaxCoordinator != nil && self.sourceColor(editor, at: keyword) == keywordColor
        }
        XCTAssertTrue(editor.undoManager === undo)

        host.rootView = AnyView(Color.clear)
        try await wait { host.layoutSubtreeIfNeeded(); return file.editorView == nil }
        file.appendText("// offscreen 中文 👋\n")
        XCTAssertNil(editor.syntaxCoordinator)
        try FileManager.default.moveItem(at: original, to: renamed)
        file.updatePath(renamed.path)
        XCTAssertNil(editor.syntaxCoordinator, "Renaming a parked editor must not start a parser")
        XCTAssertTrue(undo.canUndo)
        let changed = source + "// offscreen 中文 👋\n"
        XCTAssertEqual(storage.string, changed)

        host.rootView = sourceView()
        try await wait {
            host.layoutSubtreeIfNeeded()
            return file.editorView === scroll && editor.syntaxCoordinator != nil
        }
        let parser = Parser()
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: renamed.path))
        try parser.setLanguage(plugin.language.parser)
        let active = try XCTUnwrap(editor.syntaxCoordinator)
        let actual = try await active.tsClient.syntaxSnapshot().tree
        let expected = try XCTUnwrap(parser.parse(changed)?.rootNode)
        XCTAssertEqual(actual.rootNode?.sExpressionString, expected.sExpressionString)
        XCTAssertEqual(actual.rootNode?.range, expected.range)
        let heading = (source as NSString).range(of: "Heading").location
        let headingColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: "text.title", theme: SyntaxHighlighting.theme))
        try await wait { self.sourceColor(editor, at: heading) == headingColor }
        XCTAssertTrue(scroll.documentView === editor)
        XCTAssertTrue(editor.textStorage === storage)
        XCTAssertTrue(editor.undoManager === undo)
        undo.undo()
        XCTAssertEqual(storage.string, source)
        XCTAssertFalse(file.isDirty)
    }

    func testRenamingMountedFileChangesGrammarWithoutDiscardingUndo() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("source.swift")
        let renamed = folder.appendingPathComponent("source.md")
        let source = "# Heading\n\nlet value = 42\n"
        try Data(source.utf8).write(to: original)
        let file = FileTab(path: original.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let host = NSHostingView(rootView: SourceTextEditor(file: file, font: font,
            palette: .theme(dark: true), wrapLines: false, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        let heading = (source as NSString).range(of: "Heading").location
        let markdownColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: "text.title", theme: SyntaxHighlighting.theme))
        XCTAssertNotEqual(self.sourceColor(editor, at: heading), markdownColor)
        editor.insertText("// unsaved\n", replacementRange: NSRange(location: source.utf16.count, length: 0))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        try FileManager.default.moveItem(at: original, to: renamed)
        file.updatePath(renamed.path)
        host.rootView = SourceTextEditor(file: file, font: font,
            palette: .theme(dark: true), wrapLines: false, isFocused: false)
        try await wait { self.sourceColor(editor, at: heading) == markdownColor }
        let unsupported = folder.appendingPathComponent("source.txt")
        try FileManager.default.moveItem(at: renamed, to: unsupported)
        file.updatePath(unsupported.path)
        try await wait { self.sourceColor(editor, at: heading) == nil }
        try FileManager.default.moveItem(at: unsupported, to: original)
        file.updatePath(original.path)
        let keyword = (source as NSString).range(of: "let").location
        let keywordColor = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: "keyword", theme: SyntaxHighlighting.theme))
        try await wait { self.sourceColor(editor, at: keyword) == keywordColor }
        XCTAssertTrue((file.editorView as? NSScrollView)?.documentView === editor)
        XCTAssertTrue(editor.undoManager === undo)
        undo.undo()
        XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
        XCTAssertFalse(file.isDirty)
    }

    func testRapidNativeUnicodeReplacementsKeepParserAndBytesAligned() async throws {
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        var source = "// 中文 👋 e\u{301}\r\nlet value = 42\n"
        let mounted = try mountedPlugin(source: source)
        defer { mounted.window.close() }
        var seed: UInt64 = 0x7E57A113
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(bound))
        }
        let replacements = ["", "A", "\n", "\r\n", "👋", "中文", "e\u{301}", "/*", "*/", "let", "{ }", "\u{2028}"]
        for edit in 0..<160 {
            var boundaries = [0]
            for character in source { boundaries.append(boundaries.last! + character.utf16.count) }
            let first = next(boundaries.count)
            let last = first + next(boundaries.count - first)
            let range = NSRange(location: boundaries[first], length: boundaries[last] - boundaries[first])
            let replacement = replacements[next(replacements.count)]
            mounted.editor.insertText(replacement, replacementRange: range)
            source = (source as NSString).replacingCharacters(in: range, with: replacement)
            XCTAssertEqual(Data(mounted.editor.string.utf8), Data(source.utf8), "edit \(edit)")
            if edit % 16 == 0 || edit == 159 {
                let actual = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
                let fresh = try XCTUnwrap(parser.parse(source)?.rootNode)
                XCTAssertEqual(actual.rootNode?.range, fresh.range, "edit \(edit)")
                XCTAssertEqual(actual.rootNode?.pointRange, fresh.pointRange, "edit \(edit)")
                XCTAssertEqual(actual.rootNode?.sExpressionString, fresh.sExpressionString, "edit \(edit)")
            }
        }
    }

    func testAtomicMultiCursorUnicodeEditAndUndoKeepParserAndNativeStorageAligned() async throws {
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        let original = "// 中文 👋\nlet first = 1\nlet second = 2\n"
        let edited = "// 中文 👋\nlet 标志 = 1\nlet 标志 = 2\n"
        let mounted = try mountedPlugin(source: original)
        defer { mounted.window.close() }
        let old = original as NSString
        mounted.editor.selectedRanges = [
            NSValue(range: old.range(of: "first")),
            NSValue(range: old.range(of: "second"))
        ]
        mounted.editor.insertText("标志", replacementRange: .notFound)
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(edited.utf8))
        let changed = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        let freshlyParsed = try XCTUnwrap(parser.parse(edited)?.rootNode)
        XCTAssertEqual(changed.rootNode?.sExpressionString, freshlyParsed.sExpressionString)
        XCTAssertEqual(changed.rootNode?.range, freshlyParsed.range)
        XCTAssertEqual(changed.rootNode?.pointRange, freshlyParsed.pointRange)
        mounted.editor.undoManager?.undo()
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(original.utf8))
        let restored = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        let freshOriginal = try XCTUnwrap(parser.parse(original)?.rootNode)
        XCTAssertEqual(restored.rootNode?.sExpressionString, freshOriginal.sExpressionString)
        mounted.editor.undoManager?.redo()
        XCTAssertEqual(Data(mounted.editor.string.utf8), Data(edited.utf8))
        let redone = try await mounted.coordinator.tsClient.syntaxSnapshot().tree
        XCTAssertEqual(redone.rootNode?.sExpressionString, freshlyParsed.sExpressionString)
    }

    func testProductionNativeCoordinatesMatchUTF16ParserPoints() async throws {
        for source in ["", "let value = 1", "// 中文 👋\r\nlet value = 1\n", "// a\rb\u{2028}c\u{2029}d\n", "\n"] {
            let view = NativeCodeTextView()
            view.string = source
            let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: "fixture.swift"))
            let coordinator = SyntaxHighlightCoordinator(
                textView: view, theme: plugin.theme, language: plugin.language
            )
            let client = coordinator.tsClient
            let transform = view.syntaxPoint(at:)
            var row = 0
            var column = 0
            XCTAssertEqual(transform(0), .zero)
            for (offset, unit) in source.utf16.enumerated() {
                if unit == 10 { row += 1; column = 0 } else { column += 2 }
                XCTAssertEqual(transform(offset + 1), Point(row: row, column: column), "offset \(offset + 1) in \(source.debugDescription)")
            }
            XCTAssertNil(transform(-1))
            XCTAssertNil(transform(source.utf16.count + 1))
            let tree = try await client.syntaxSnapshot().tree
            let parser = Parser()
            try parser.setLanguage(plugin.language.parser)
            let expected = try XCTUnwrap(parser.parse(source)?.rootNode)
            XCTAssertEqual(tree.rootNode?.range, expected.range)
            XCTAssertEqual(tree.rootNode?.pointRange, expected.pointRange)
        }
    }

    #if DEBUG
    func testNativeSourceRetiresEveryBlockedSyntaxStageWithoutLosingSavedBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("source.swift")
        let siblingURL = directory.appendingPathComponent("sibling.txt")
        try Data("independent\n".utf8).write(to: siblingURL)
        let initial = "let needle = Capitalized.method()\r\n"
            + String(repeating: "let more = Capitalized.method(\"中文👋\")\r\n", count: 1_000)
        let obsolete = initial.replacingOccurrences(of: "let needle", with: "let obsolete")
        let prefix = "// 已保存 👩🏽‍💻\r\n"
        let expected = prefix + obsolete
        let plugin = try XCTUnwrap(SyntaxHighlighting.configuration(for: target.path))
        let theme = plugin.theme
        let parser = Parser()
        try parser.setLanguage(plugin.language.parser)
        let fresh = try XCTUnwrap(parser.parse(expected)?.rootNode)
        let layout = DockWindowLayout()
        for stage in NativeSyntaxStageLatch.Stage.allCases {
            let latch = NativeSyntaxStageLatch(stage,
                entered: expectation(description: "Obsolete native work enters \(stage)"),
                released: expectation(description: "Obsolete native input at \(stage) was released"))
            defer { latch.release() }
            try Data(initial.utf8).write(to: target)
            let project = Project(customDirectory: directory.path, layout: layout)
            project.openFile(siblingURL.path)
            let sibling = try XCTUnwrap(project.selectedTab)
            project.openFile(target.path)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else { return XCTFail("Actual project must open source FileTab") }
            try await file.waitForText()
            file.takeSourceSyntaxPreparation()?.cancel()

            let root = TreeSitterClient(language: Language(language: plugin.language.parser)) { text in
                let tracked = text == obsolete && (stage == .reader || stage == .parser)
                let owner = tracked ? NativeSyntaxStageLatch.ReaderLease(latch.released) : nil
                if tracked { latch.pause(.reader) }
                let reader = Parser.utf16SnapshotReader(for: text)
                return { offset, point in
                    if tracked, offset > 0 { latch.pause(.parser) }
                    return withExtendedLifetime(owner) { reader(offset, point) }
                }
            }
            root.replaceContent(initial)
            let editor = FocusReportingTextView(
                contentStorage: file.nativeContentStorage, undoManager: file.documentUndoManager,
                evaluateSyntaxViewport: { request, snapshot in
                    guard snapshot.text == obsolete, stage != .reader, stage != .parser else {
                        return await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
                    }
                    latch.track(snapshot.tree)
                    defer { latch.released.fulfill() }
                    let result = await SyntaxViewportQuery.$testingCheckpoint.withValue({ point in
                        switch point {
                        case .query: latch.pause(.query)
                        case .predicate: latch.pause(.predicate)
                        case .childParser: break
                        }
                    }) {
                        await SyntaxViewportQuery.evaluate(request, snapshot: snapshot)
                    }
                    latch.pause(.beforeNativeCommit)
                    return result
                }
            )
            let scroll = NativeEditorScrollView(frame: NSRect(x: 0, y: 0, width: 620, height: 450))
            scroll.contentView = NativeCodeClipView()
            scroll.documentView = editor
            editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            editor.setSourceBaseForeground(EditorPalette.theme(dark: true).text)
            editor.configureWrapping(false, viewportWidth: scroll.bounds.width)
            let coordinator = SourceTextEditor.Coordinator(file: file)
            file.editorCoordinator = coordinator
            file.editorView = scroll
            coordinator.attach(textView: editor, scrollView: scroll)
            editor.installSyntaxHighlighting(plugin, preparation: SyntaxSourcePreparation(root: root))
            let window = NSWindow(contentRect: NSRect(x: -1800, y: -1800, width: 620, height: 450),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            window.orderBack(nil)
            defer { window.close() }
            scroll.layoutSubtreeIfNeeded()
            try await wait { self.sourceColor(editor, at: 0) != nil }

            let undo = file.documentUndoManager
            undo.groupsByEvent = false
            func replace(_ text: String, in range: NSRange) {
                undo.beginUndoGrouping()
                editor.breakUndoCoalescing()
                editor.insertText(text, replacementRange: range)
                editor.breakUndoCoalescing()
                undo.endUndoGrouping()
            }
            replace(obsolete, in: NSRange(location: 0, length: initial.utf16.count))
            await fulfillment(of: [latch.entered], timeout: 6)
            guard latch.hasEntered else { continue }
            replace(prefix, in: NSRange(location: 0, length: 0))
            file.documentUndoManager.undo()
            XCTAssertEqual(Data(file.text.utf8), Data(obsolete.utf8), "\(stage) Undo must retain the previous edit")
            file.documentUndoManager.redo()
            XCTAssertEqual(Data(file.text.utf8), Data(expected.utf8), "\(stage)")
            XCTAssertEqual(try Data(contentsOf: target), Data(initial.utf8))
            project.selectTab(sibling.id)
            scroll.isHidden = true
            XCTAssertEqual(project.selectedTab?.id, sibling.id)
            XCTAssertNil(editor.syntaxCoordinator, "\(stage) should release the presentation owner")
            XCTAssertNil(root.currentRevision)

            await file.save()
            XCTAssertEqual(try Data(contentsOf: target), Data(expected.utf8), "\(stage)")
            XCTAssertFalse(file.isDirty)
            project.closeContent(tab.content)
            XCTAssertFalse(project.tabs.contains(where: { $0.id == tab.id }))
            XCTAssertNil(scroll.documentView)
            XCTAssertTrue(file.text.isEmpty, "A retained old owner must release source bytes")

            let releasedAt = DispatchTime.now().uptimeNanoseconds
            latch.release()
            await fulfillment(of: [latch.released], timeout: 8)
            try await wait { !latch.hasLiveQueryTree }
            let releaseMS = Double(DispatchTime.now().uptimeNanoseconds - releasedAt) / 1e6
            do {
                _ = try await root.syntaxSnapshot()
                XCTFail("A retired native parser returned an old snapshot")
            } catch TreeSitterClientError.staleContent {}
            project.openFile(target.path)
            let reopened = try XCTUnwrap(project.selectedTab)
            guard case .file(let next) = reopened.content else { return XCTFail("Reopen must load a new source") }
            XCTAssertFalse(next === file)
            try await next.waitForText()
            XCTAssertEqual(Data(next.text.utf8), Data(expected.utf8))
            let host = NSHostingView(rootView: SourceTextEditor(file: next,
                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                palette: .theme(dark: true), wrapLines: false, isFocused: false))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await wait { next.editorView != nil }
            let newEditor = try XCTUnwrap((next.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
            try await wait { newEditor.syntaxCoordinator != nil }
            let newSyntax = try XCTUnwrap(newEditor.syntaxCoordinator)
            XCTAssertFalse(newSyntax.tsClient === root)
            let snapshot = try await newSyntax.tsClient.syntaxSnapshot()
            XCTAssertEqual(snapshot.tree.rootNode?.sExpressionString, fresh.sExpressionString)
            XCTAssertEqual(snapshot.tree.rootNode?.pointRange, fresh.pointRange)
            try await wait {
                self.sourceColor(newEditor, at: 0)
                    == SyntaxHighlightCoordinator.themeColor(for: "comment", theme: theme)
            }
            XCTAssertNil(self.sourceColor(editor, at: 0))
            XCTAssertEqual(try Data(contentsOf: target), Data(expected.utf8))
            project.closeContent(reopened.content)
            print("P2_STAGE_RETIRE stage=\(stage) exactBytes=\(expected.utf8.count) obsoleteWorkReleasedByMs=\(releaseMS)")
        }
    }
    #endif
}

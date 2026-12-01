import Foundation
import SwiftTreeSitter
import XCTest
@testable import Bailey

@MainActor
final class HighlightQueryCacheTests: XCTestCase {
    func testDirectSourceOpenStartsQueryBeforeMountWithoutSeedingPreviewOrRestoredFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Index.md")
        let preview = folder.appending(path: "Preview.md")
        let restored = folder.appending(path: "Parked.json")
        let selected = folder.appending(path: "Selected.swift")
        let text = "func generated() -> Int { 42 }\n"
        try Data("[Preview](Preview.md#details)\n".utf8).write(to: source)
        try Data("# Details\n".utf8).write(to: preview)
        try Data("{\"stays\": \"parked\"}\n".utf8).write(to: restored)
        try Data(text.utf8).write(to: selected)

        let cache = HighlightQueryCache.shared
        let markdown = try XCTUnwrap(SyntaxHighlighting.language(for: source.path))
        let json = try XCTUnwrap(SyntaxHighlighting.language(for: restored.path))
        let swift = try XCTUnwrap(SyntaxHighlighting.language(for: selected.path))
        // The process cache may already be warm after another host case.
        // A dedicated invocation of this same test verifies the cold branch.
        let readySwift = cache.cached(swift)
        let unrelated: [(SyntaxLanguage, HighlightQueryCache.Kind)] = [
            (markdown, .highlights), (markdown, .injections), (json, .highlights),
        ]
        let before = unrelated.map { cache.isComplete($0.0, kind: $0.1) }

        let project = Project(customDirectory: folder.path, layout: .init())
        defer { project.terminateAll() }
        let parkedTab = project.restoreTab(from: .init(content: .file(path: restored.path, editorState: nil),
                                                       historyKey: nil, localFile: true))
        guard case .file(let parked) = parkedTab.content else { return XCTFail("Missing restored file") }
        let tab = project.restoreTab(from: .init(content: .file(path: source.path, editorState: nil),
                                                historyKey: nil, localFile: true))
        project.selectTab(tab.id)
        guard case .file(let origin) = tab.content else { return XCTFail("Missing restored reader") }
        try await origin.waitForText()
        project.setFilePreviewMode(.preview, for: tab)
        let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        let link = try XCTUnwrap(URL(string: "Preview.md#details"))
        let opened = await project.openMarkdownLink(.reader(link), from: origin, origin: .tab(tab.id),
                                                     in: group.id, isCurrent: { true })
        XCTAssertTrue(opened)
        guard case .file(let reader)? = project.focusedContent else { return XCTFail("Missing reader destination") }
        XCTAssertEqual(reader.path, preview.path)
        try await reader.waitForText()
        XCTAssertTrue(reader.showsFilePreview)

        // One Files single-click selects Source without requesting keyboard
        // focus. No SwiftUI/AppKit source surface is mounted in this test.
        project.openFile(selected.path, activating: false)
        guard case .file(let actual)? = project.selectedTab?.content else { return XCTFail("Missing selected source") }
        XCTAssertEqual(actual.path, selected.path)
        try await actual.waitForText()
        XCTAssertEqual(actual.text, text)
        XCTAssertNil(actual.editorView)

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !cache.isComplete(swift), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let prepared = try XCTUnwrap(cache.cached(swift), "Open must prepare the query before any view attaches")
        if let readySwift { XCTAssertTrue(readySwift === prepared, "An open must reuse the already-warm query") }
        for file in [parked, origin, reader] {
            XCTAssertNil(file.editorView)
            XCTAssertNil(file.takeSourceSyntaxPreparation(), "Preview and restore must not create a native parse")
        }
        XCTAssertEqual(unrelated.map { cache.isComplete($0.0, kind: $0.1) }, before,
                       "Preview or restore must not seed an unrelated query")
        print("SYNTAX_QUERY_BEFORE_MOUNT swift_initial=\(readySwift == nil ? "cold" : "warm") unrelated_initial=\(before)")
    }
    func testMissingFixedResourceDoesNotPoisonTheOtherKind() async throws {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let cache = HighlightQueryCache()
        let missing = await cache.query(for: language, kind: .injections)
        XCTAssertNil(missing)
        XCTAssertTrue(cache.isComplete(language, kind: .injections))
        for _ in 0..<4 {
            let repeated = await cache.query(for: language, kind: .injections)
            XCTAssertNil(repeated)
        }
        XCTAssertFalse(cache.isComplete(language))
        let root = await cache.query(for: language)
        XCTAssertNotNil(root)
        let grammar = try XCTUnwrap(language.grammarIndex)
        XCTAssertNil(SyntaxLanguage.compileQuery(grammarIndex: grammar,
                                                 data: Data("(not_a_real_node) @keyword".utf8)))
    }

    func testConcurrentLanguagesAndCancelledWaiterDoNotRepeatTheFixedQuery() async throws {
        let cache = HighlightQueryCache()
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.ts"))
        let unopened = try XCTUnwrap(SyntaxHighlighting.language(for: "unopened.py"))
        cache.prepare(language)
        cache.prepare(.tsx)
        let cancelled = Task { await cache.query(for: language) }
        let first = Task { await cache.query(for: language) }
        let second = Task { await cache.query(for: language) }
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertNil(cancelledResult)
        let ready = try XCTUnwrap(secondResult)
        XCTAssertTrue(firstResult === ready)
        XCTAssertTrue(cache.cached(language) === ready)
        let tsxResult = await cache.query(for: .tsx)
        XCTAssertNotNil(tsxResult)
        XCTAssertFalse(tsxResult === ready)
        XCTAssertFalse(cache.isComplete(unopened))
        XCTAssertFalse(cache.isComplete(language, kind: .injections))
    }

    func testUsableRootQueryDoesNotWaitForTheFixedInjectionQuery() async throws {
        let cache = HighlightQueryCache()
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.md"))
        let rootResult = await cache.query(for: language)
        let rootQuery = try XCTUnwrap(rootResult)
        let index = try XCTUnwrap(language.grammarIndex)
        let unopened = try XCTUnwrap(SyntaxHighlighting.language(for: "unopened.go"))
        XCTAssertTrue(cache.readyChildren().highlights.isEmpty, "A root may be ready before its injected children")
        XCTAssertFalse(cache.isComplete(unopened))
        cache.prepare(language)
        XCTAssertFalse(cache.isComplete(language, kind: .injections))
        let fence = String(repeating: "\u{60}", count: 3)
        let text = "# Heading\n\n" + fence + "swift\nlet x = 42\n" + fence + "\n"
        let parser = Parser()
        try parser.setLanguage(language.parser)
        let tree = try XCTUnwrap(parser.parse(text))
        let root = try XCTUnwrap(tree.rootNode)
        let context = SwiftTreeSitter.Predicate.Context(string: text)
        let rootCaptures = rootQuery.execute(node: root, in: tree).resolve(with: context).highlights()
        XCTAssertTrue(rootCaptures.contains { $0.range.location == 0 })
        let injection = await cache.query(for: language, kind: .injections)
        let embedded = try XCTUnwrap(injection).execute(node: root, in: tree).resolve(with: context).injections()
        XCTAssertTrue(embedded.contains {
            $0.language == "swift" && $0.ranges.contains {
                (text as NSString).substring(with: $0.bytes.range).contains("let x = 42")
            }
        })
        XCTAssertTrue(cache.cached(language) === rootQuery)
        let ready = cache.readyChildren()
        XCTAssertTrue(ready.highlights[index] === rootQuery)
        XCTAssertTrue(ready.injections[index] === injection)
        XCTAssertFalse(cache.isComplete(unopened), "Borrowing fixed pairs must not schedule unrelated languages")
    }

    func testPreparedQueriesCompleteWithoutRetainingAnActiveWaiter() async throws {
        let cache = HighlightQueryCache()
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.md"))
        cache.prepare(language)
        let first = Task { await cache.query(for: language) }
        let second = Task { await cache.query(for: language, kind: .injections) }
        first.cancel(); second.cancel()
        let a = await first.value
        let b = await second.value
        XCTAssertNil(a)
        XCTAssertNil(b)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(cache.isComplete(language) && cache.isComplete(language, kind: .injections)),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(3))
        }
        let root = try XCTUnwrap(cache.cached(language))
        let embedded = try XCTUnwrap(cache.cached(language, kind: .injections))
        XCTAssertFalse(root === embedded)
        let warmed = await cache.query(for: language)
        XCTAssertTrue(warmed === root)
    }
}

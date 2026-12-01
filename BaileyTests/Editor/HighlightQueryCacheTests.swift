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
        XCTAssertFalse(cache.isComplete(markdown))
        XCTAssertFalse(cache.isComplete(json))
        XCTAssertFalse(cache.isComplete(swift))

        let project = Project(customDirectory: folder.path, layout: .init())
        defer { project.terminateAll() }
        _ = project.restoreTab(from: .init(content: .file(path: restored.path, editorState: nil),
                                          historyKey: nil, localFile: true))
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
        XCTAssertNotNil(cache.cached(swift), "The selected file open must prepare before any view attaches")
        XCTAssertFalse(cache.isComplete(markdown))
        XCTAssertFalse(cache.isComplete(markdown, kind: .injections))
        XCTAssertFalse(cache.isComplete(json))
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
            $0.name == "swift" && (text as NSString).substring(with: $0.range).contains("let x = 42")
        })
        XCTAssertTrue(cache.cached(language) === rootQuery)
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

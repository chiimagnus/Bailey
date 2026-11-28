import AppKit
import Foundation
import XCTest
@testable import Bailey

@MainActor
final class MarkdownNavigationTests: XCTestCase {
    func testSourceHitIncludesTheWholeApostrophePathAndResolvesItsRealFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let documents = root.appending(path: "docs")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        try Data().write(to: index)
        // A truncated hit would appear to succeed but would open another document.
        try Data("wrong file".utf8).write(to: root.appending(path: "Guide.md"))
        let resource = PreviewResource(path: index.path, directory: root.path, backend: LocalWorkspaceBackend.shared)
        let cases = [("./docs/O'Brien.md", [""]),
                     ("./docs/O'Brien Guide.md", ["\"", "'", "`"]),
                     ("./docs/rock-'n'-roll.md", ["", "'", "\""]),
                     ("./docs/a 'draft' Guide.md", ["\"", "`"])]
        for (token, markers) in cases {
            let target = documents.appending(path: (token as NSString).lastPathComponent)
            try Data("right file".utf8).write(to: target)
            for marker in markers {
                let text = "See \(marker)\(token)\(marker), then the unrelated Guide.md." as NSString
                let range = text.range(of: token)
                for offset in range.location..<NSMaxRange(range) {
                    let hit = try XCTUnwrap(MarkdownSourceLink.literal(at: offset, in: text), "\(marker)\(token) @ \(offset)")
                    XCTAssertEqual(hit.range, range)
                    XCTAssertEqual(hit.action, .sourcePath(token))
                }
                let action = try XCTUnwrap(MarkdownSourceLink.literal(at: NSMaxRange(range) - 2, in: text)?.action)
                let resolved = try await resource.resolvedNavigation(action)
                XCTAssertEqual(resolved.path, target.path)
            }
        }
    }

    func testNativePhysicalLineSnapshotSurvivesEqualLengthEditAndKeepsDocumentCoordinates() async throws {
        let view = NativeCodeTextView()
        for ending in ["\n", "\r", "\r\n", "\u{85}", "\u{2028}", "\u{2029}"] {
            let path = "./docs/O'Brien Guide.md"
            let value = "🧪前文\(ending)\"\(path)\"\(ending)tail.md" as NSString
            view.text = value as String
            let storage = try XCTUnwrap(view.textStorage)
            let tokenRange = value.range(of: path)
            let offset = value.range(of: "Guide").location
            let range = try XCTUnwrap(view.nativeLineRange(containingUTF16: offset))
            XCTAssertEqual(range, value.lineRange(for: NSRange(location: offset, length: 1)))
            let oldLine = storage.mutableString.substring(with: range)
            storage.replaceCharacters(in: NSRange(location: offset, length: 5), with: "Notes")
            XCTAssertEqual(view.nativeLineRange(containingUTF16: offset), range)
            let newLine = storage.mutableString.substring(with: range)
            let oldHit = await MarkdownSourceLink.literal(at: offset, inLine: oldLine, startingAt: range.location)
            let newHit = await MarkdownSourceLink.literal(at: offset, inLine: newLine, startingAt: range.location)
            XCTAssertEqual(oldHit, .init(range: tokenRange, action: .sourcePath(path)))
            XCTAssertEqual(newHit, .init(range: tokenRange, action: .sourcePath("./docs/O'Brien Notes.md")))
            for index in (NSMaxRange(range) - ending.utf16.count)..<NSMaxRange(range) {
                let separator = await MarkdownSourceLink.literal(at: index, inLine: newLine, startingAt: range.location)
                XCTAssertNil(separator)
            }
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await MarkdownSourceLink.literal(at: offset, inLine: newLine, startingAt: range.location)
            }.value
            XCTAssertNil(cancelled)
        }
    }

    func testLongGeneratedSourceLinePreservesOnlyTheHitPath() async throws {
        let prefix = String(repeating: "\"a.md\" ", count: 65_536)
        let storage = NSMutableAttributedString(string: prefix + #""first 'doc.md" ./middle.md 'last.md'"#)
        let text = storage.mutableString
        let line = text.substring(with: NSRange(location: 0, length: text.length))
        for (token, at) in [("a.md", 32_768 * 7 + 3), ("./middle.md", text.range(of: "middle").location)] {
            let start = ContinuousClock.now
            for _ in 0..<5 {
                let result = await MarkdownSourceLink.literal(at: at, inLine: line, startingAt: 0)
                let hit = try XCTUnwrap(result)
                XCTAssertEqual(hit.action, .sourcePath(token))
                XCTAssertEqual(text.substring(with: hit.range), token)
            }
            print("MARKDOWN_LITERAL_HITS units=\(text.length) location=\(at) count=5 elapsed=\(start.duration(to: .now))")
        }
    }

    func testMarkdownHTMLAndReferenceLinksOpenExtensionlessFilesAndRespectRealColonNames() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        let body = """
            [literal](README:2)

            [located][build]

            [build]: Makefile:2:3

            <a href="LICENSE:2">license</a>
            """
        try Data(body.utf8).write(to: index)
        for name in ["README", "README:2", "Makefile", "LICENSE"] {
            try Data("abc\r\n中文text".utf8).write(to: root.appending(path: name))
        }
        let document = try await MarkdownDocument.parse(body)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.closeAll() }
        let rows = document.blocks.compactMap { block -> AttributedString? in
            guard case .paragraph(let nodes) = block.content else { return nil }
            return MarkdownNativeText.attributed(nodes)
        }
        let cases: [(label: String, token: String, file: String, offset: Int?)] = [
            ("literal", "README:2", "README:2", nil),
            ("located", "[located][build]", "Makefile", 7),
            ("license", #"href="LICENSE:2""#, "LICENSE", 5)
        ]
        for row in cases {
            let range = (body as NSString).range(of: row.token)
            let hit = try XCTUnwrap(document.sourceLinks.link(at: range.location + range.length / 2)?.action, row.token)
            let label = try XCTUnwrap(rows.first { String($0.characters) == row.label }, row.label)
            let readerURL = try XCTUnwrap(label.runs.first { $0.link != nil }?.link, row.label)
            XCTAssertEqual(hit.url, readerURL)
            for action in [hit, .reader(readerURL)] {
                project.openLocalFile(index.path)
                let tab = try XCTUnwrap(project.focusedTab)
                guard case .file(let source) = tab.content else { return XCTFail("Missing source") }
                try await source.waitForText()
                project.setFilePreviewMode(action.fromSource ? .source : .preview, for: tab)
                let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
                let opened = await project.openMarkdownLink(action, from: source, origin: .tab(tab.id),
                                                            in: group.id, isCurrent: { true })
                XCTAssertTrue(opened, row.label)
                guard case .file(let target)? = project.focusedContent else { return XCTFail("Missing destination") }
                XCTAssertEqual(target.path, root.appending(path: row.file).path)
                try await target.waitForText()
                XCTAssertEqual(target.pendingMarkdownSource?.offset, row.offset)
            }
        }
        for destination in ["custom:2", "https:2", "file:2"] {
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(destination))
            XCTAssertNotNil(url.scheme)
            XCTAssertFalse(MarkdownInline.isNavigable(url))
        }
    }
}

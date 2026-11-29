import AppKit
import Foundation
import XCTest
@testable import Bailey

@MainActor
final class MarkdownNavigationTests: XCTestCase {
    func testBareLinkCandidatesAreLocalAndResolveExistingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let docs = root.appending(path: "docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = PreviewResource(path: root.appending(path: "Index.md").path,
                                       directory: root.path, backend: LocalWorkspaceBackend.shared)
        let cases = ["./docs/O'Brien.md", "./docs/中文.md", "README", "docs/a(b).txt"]
        for token in cases {
            let path = root.appending(path: token).standardizedFileURL
            try Data("file".utf8).write(to: path)
            for wrapper in ["", "`", "\""] {
                let text = "🧪 text \(wrapper)\(token)\(wrapper), end" as NSString
                let range = text.range(of: token)
                for offset in range.location..<NSMaxRange(range) {
                    let hit = try XCTUnwrap(MarkdownSourceLink.bare(at: offset, in: text), token)
                    XCTAssertEqual(hit.range, range)
                    XCTAssertEqual(hit.action, .sourcePath(token))
                }
                let action = try XCTUnwrap(MarkdownSourceLink.bare(at: range.location, in: text)?.action)
                let result = try await resource.resolvedNavigation(action)
                XCTAssertEqual(result.path, path.path)
            }
        }
        let missing = "not-present.md" as NSString
        let action = try XCTUnwrap(MarkdownSourceLink.bare(at: 1, in: missing)?.action)
        do {
            _ = try await resource.resolvedNavigation(action)
            XCTFail("A nonexistent path must not resolve")
        } catch WorkspaceError.notFound {}
        let prose = "just words" as NSString
        XCTAssertNil(MarkdownSourceLink.bare(at: 1, in: prose))
        let long = (String(repeating: "a", count: 10_000) + ".md") as NSString
        XCTAssertNil(MarkdownSourceLink.bare(at: 5_000, in: long))
        let prefix = String(repeating: "x ", count: 65_536)
        let document = (prefix + "docs/中文.md") as NSString
        let range = document.range(of: "docs/中文.md")
        XCTAssertEqual(MarkdownSourceLink.bare(at: range.location, in: document)?.range, range)
    }

    func testSourceNavigationSharesAnchorIndexAndReleasesProjectionAcrossDocumentChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Index.md")
        let original = "[Jump](#before)\n\n# Before\n"
        try Data(original.utf8).write(to: url)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.closeAll() }
        project.openLocalFile(url.path)
        let tab = try XCTUnwrap(project.focusedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Missing file") }
        try await file.waitForText()
        XCTAssertNil(file.currentSourceNavigation)

        let reader = UUID()
        await file.retainMarkdown(reader)?.value
        weak var projection = file.currentMarkdownSnapshot
        let loaded = await file.sourceNavigation()
        let first = try XCTUnwrap(loaded)
        XCTAssertTrue(first === projection?.document.navigationIndex)
        file.releaseMarkdown(reader)
        XCTAssertNil(projection)
        XCTAssertTrue(file.currentSourceNavigation === first)

        let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        let opened = await project.openMarkdownLink(.sourceURL(try XCTUnwrap(URL(string: "#before"))),
            from: file, origin: .tab(tab.id), in: group.id, isCurrent: { true })
        XCTAssertTrue(opened)
        XCTAssertEqual(file.pendingMarkdownSource?.offset, (original as NSString).range(of: "# Before").location)
        XCTAssertTrue(file.currentSourceNavigation === first, "A source anchor must reuse the actual shared index")
        XCTAssertNil(file.markdownSnapshot, "Source navigation must not retain the reader projection")

        file.nativeTextStorage.replaceCharacters(in: (original as NSString).range(of: "Before"), with: "After!")
        XCTAssertNil(file.currentSourceNavigation)
        let edited = await file.sourceNavigation()
        let second = try XCTUnwrap(edited)
        XCTAssertFalse(second === first)
        XCTAssertNil(second.anchorTarget("before"))
        XCTAssertNotNil(second.anchorTarget("after"))
        XCTAssertNil(file.markdownSnapshot)

        await file.save()
        XCTAssertFalse(file.isDirty)
        file.deactivate()
        XCTAssertNil(file.currentSourceNavigation)
        let activeAgain = await file.sourceNavigation()
        XCTAssertNotNil(activeAgain)
        XCTAssertFalse(activeAgain === second)

        let reopenedReader = UUID()
        await file.retainMarkdown(reopenedReader)?.value
        let readerIndex = try XCTUnwrap(file.currentMarkdownSnapshot?.document.navigationIndex)
        XCTAssertTrue(file.currentSourceNavigation === readerIndex, "Reader mount must not retain two navigation indexes")
        file.releaseMarkdown(reopenedReader)
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertTrue(file.currentSourceNavigation === readerIndex)
        let renamed = root.appending(path: "Renamed.md")
        try FileManager.default.moveItem(at: url, to: renamed)
        file.updatePath(renamed.path)
        XCTAssertNil(file.currentSourceNavigation)
        let afterRename = await file.sourceNavigation()
        XCTAssertNotNil(afterRename)
        XCTAssertFalse(afterRename === activeAgain)
        file.retireContent()
        XCTAssertNil(file.currentSourceNavigation)
        XCTAssertNil(file.markdownSnapshot)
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
            let hit = try XCTUnwrap(document.navigationIndex.link(at: range.location + range.length / 2)?.action, row.token)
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

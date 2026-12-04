import AppKit
import XCTest
import Quartz
import ZIPFoundation
@testable import Bailey

@MainActor final class OfficeDocumentPreviewTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/" + name)
    }

    private func load(_ url: URL, workspace: String? = nil) async -> FileTab {
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: workspace)
        file.loadIfNeeded()
        try? await file.waitForText()
        return file
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func package(part: Data, extraEntries: [String: Data] = [:]) throws -> Data {
        let archive = try Archive(accessMode: .create)
        let entries = [
            "_rels/.rels": Data(#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/></Relationships>"#.utf8),
            "[Content_Types].xml": Data(#"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/></Types>"#.utf8),
            "ppt/presentation.xml": part
        ].merging(extraEntries) { _, replacement in replacement }
        for (name, data) in entries {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    private func modifyingPackage(_ name: String, _ additions: [String: Data]) throws -> Data {
        let original = try Archive(data: Data(contentsOf: fixture(name)), accessMode: .read)
        let copy = try Archive(accessMode: .create)
        func append(_ name: String, _ data: Data) throws {
            try copy.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                              compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        for entry in original where additions[entry.path] == nil {
            guard entry.type == .file else { continue }
            var data = Data()
            _ = try original.extract(entry) { data.append($0) }
            try append(entry.path, data)
        }
        for (name, data) in additions { try append(name, data) }
        return try XCTUnwrap(copy.data)
    }

    func testMalformedSlideAndExternalImageNeverReachQuickLook() async throws {
        let fallbackCases = [
            ("deck.pptx", "ppt/slides/slide2.xml", "<p:broken>"),
            ("deck.pptx", "ppt/slides/slide2.xml", #"<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"/>"#),
            ("workbook.xlsx", "xl/worksheets/sheet2.xml", #"<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>"#),
            ("deck.pptx", "ppt/slides/_rels/slide2.xml.rels", #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" TargetMode="External" Target="https://example.invalid/linked-image.png"/></Relationships>"#)
        ]
        for (name, part, contents) in fallbackCases {
            let url = try directory().appendingPathComponent(name)
            try modifyingPackage(name, [part: Data(contents.utf8)]).write(to: url)
            let file = await load(url)
            defer { file.retireContent() }
            file.prepareDocumentPreview()
            XCTAssertNil(file.documentPreview, "Unverified package must not create a native preview")
            XCTAssertTrue(file.canOpenDocumentExternally, "The actual local original remains available for explicit external open")
        }
    }

    func testExternalDocumentURLKeepsTheValidatedOriginalInsteadOfTheAlias() async throws {
        let root = try directory()
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let docs = workspace.appendingPathComponent("docs", isDirectory: true)
        let separate = root.appendingPathComponent("separate", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: separate, withIntermediateDirectories: true)
        let original = docs.appendingPathComponent("report.docx")
        let outside = separate.appendingPathComponent(original.lastPathComponent)
        let alias = workspace.appendingPathComponent("alias")
        let bytes = try Data(contentsOf: fixture("document.docx"))
        try bytes.write(to: original)
        try bytes.write(to: outside)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: docs)
        let file = FileTab(path: alias.appendingPathComponent(original.lastPathComponent).path,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           openingReadDirectory: workspace.path)
        file.loadIfNeeded()
        try? await file.waitForText()
        defer { file.retireContent() }
        XCTAssertTrue(file.canOpenDocumentExternally)
        let target = try await file.externalDocumentURL { true }
        XCTAssertNotEqual(target.path, file.path)
        XCTAssertEqual(target.path, try LocalWorkspaceBackend.readableFile(at: original.path).path)
        XCTAssertEqual(try Data(contentsOf: target), bytes)

        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: separate)
        do {
            _ = try await file.externalDocumentURL { true }
            XCTFail("A path no longer within the accepted workspace must not be handed off")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        do {
            _ = try await file.externalDocumentURL { false }
            XCTFail("An inactive target cannot be handed off")
        } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertEqual(try Data(contentsOf: outside), bytes)
    }

    func testWordAllowsExternalOpenWithoutCreatingARenderer() async throws {
        let url = try directory().appendingPathComponent("外开.DOCX")
        let original = try Data(contentsOf: fixture("document.docx"))
        try original.write(to: url)
        let file = await load(url)
        defer { file.retireContent() }
        XCTAssertTrue(file.canOpenDocumentExternally)
        file.prepareDocumentPreview()
        XCTAssertNil(file.documentPreview, "The first version does not render Word in-app")
        XCTAssertFalse(file.offersTextEncoding)
        XCTAssertFalse(file.canPreviewFile)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testCorruptedEntryChecksumIsRejected() async throws {
        var data = try package(part: Data(#"<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"/>"#.utf8))
        let central = try XCTUnwrap(data.range(of: Data([0x50, 0x4b, 0x01, 0x02])))
        data[central.lowerBound + 16] ^= 0xff
        do {
            _ = try await ReadOnlyDocument.decode(data, path: "/test.pptx")
            XCTFail("CRC validation is the caller's responsibility in ZIPFoundation")
        } catch { }
    }

    func testEarlyEndOfArchiveEnumerationCannotAcceptPartialPresentation() async throws {
        var data = try package(part: Data(#"<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"/>"#.utf8))
        let footer = try XCTUnwrap(data.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards)).lowerBound
        data[footer + 8] += 1
        data[footer + 10] += 1
        do {
            _ = try await ReadOnlyDocument.decode(data, path: "/incomplete.pptx")
            XCTFail("A PPTX with an incomplete central directory must not reach Quick Look")
        } catch { }

        let url = try directory().appendingPathComponent("incomplete.pptx")
        try data.write(to: url)
        let file = await load(url)
        defer { file.retireContent() }
        file.prepareDocumentPreview()
        guard case .unavailable = file.content else { return XCTFail("The file tab must reject the incomplete package") }
        XCTAssertNil(file.documentPreview)
        XCTAssertTrue(file.canOpenDocumentExternally)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testBogusDocumentPartIsNotAcceptedAsPresentation() async throws {
        for part in ["<not-a-word-document/>", "<p:presentation>broken"] {
            let data = try package(part: Data(part.utf8))
            do {
                _ = try await ReadOnlyDocument.decode(data, path: "/test.pptx")
                XCTFail("An invalid main part must not become a blank successful document")
            } catch { }
        }
    }

    func testPackageTraversalEntitiesAndExpansionBudgetAreRejected() async throws {
        let xml = Data(#"<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"/>"#.utf8)
        for extra in [
            ["../outside": Data("outside".utf8)],
            ["ppt/huge": Data(repeating: 0, count: ReadOnlyDocument.expandedLimit + 1)],
            ["ppt/presentation.xml": Data(#"<!DOCTYPE p:presentation [<!ENTITY secret "forbidden">]><p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">&secret;</p:presentation>"#.utf8)]
        ] {
            do {
                _ = try await ReadOnlyDocument.decode(try package(part: xml, extraEntries: extra), path: "/test.pptx")
                XCTFail("Unsafe package must not be forwarded to a renderer")
            } catch { }
        }
    }

    func testReadOnlyDocumentDoesNotOfferEncodingSourceOrSaving() async throws {
        let url = try directory().appendingPathComponent("幻灯片.PPTX")
        let original = try Data(contentsOf: fixture("deck.pptx"))
        try original.write(to: url)
        let file = await load(url)
        defer { file.retireContent() }
        XCTAssertFalse(file.offersTextEncoding)
        XCTAssertFalse(file.canPreviewFile)
        XCTAssertFalse(file.setFilePreview(true))
        XCTAssertFalse(file.isDirty)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertNil(file.documentPreview, "Reading metadata cannot start a native renderer")
    }

    func testValidTextWithOfficeSuffixStillUsesText() async throws {
        let url = try directory().appendingPathComponent("plain.docx")
        try Data("PK is ordinary text, 不是 ZIP".utf8).write(to: url)
        let file = await load(url)
        defer { file.retireContent() }
        guard case .text = file.content else { return XCTFail("Expected genuine text fallback") }
    }

    func testSameBytesKeepTheSamePreviewAndChangedBytesRetireIt() async throws {
        let url = try directory().appendingPathComponent("changing.pptx")
        try Data(contentsOf: fixture("deck.pptx")).write(to: url)
        let file = await load(url)
        defer { file.retireContent() }
        file.prepareDocumentPreview()
        let original = try XCTUnwrap(file.documentPreview)
        file.refreshWhenSelected()
        try? await file.waitForText()
        XCTAssertTrue(file.documentPreview === original)
        try Data(contentsOf: fixture("workbook.xlsx")).write(to: url, options: .atomic)
        file.refreshWhenSelected()
        try? await file.waitForText()
        guard case .document(let bytes) = file.content else { return XCTFail("Expected new document") }
        XCTAssertEqual(bytes.kind, .workbook)
        XCTAssertNil(file.documentPreview)
        XCTAssertTrue(original.container.subviews.isEmpty)
    }

    func testQuickLookUsesAnOwnedSnapshotAcrossRemountAndRemovesItOnRetirement() async throws {
        let file = await load(fixture("deck.pptx"))
        file.prepareDocumentPreview()
        let owner = try XCTUnwrap(file.documentPreview)
        let first = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(contentRect: first.frame, styleMask: [.titled], backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false
        second.isReleasedWhenClosed = false
        defer { file.retireContent(); first.close(); second.close() }
        first.contentView = owner.container
        owner.prepare()
        let deadline = ContinuousClock.now + .seconds(10)
        while owner.container.subviews.isEmpty, owner.error == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let preview = try XCTUnwrap(owner.container.subviews.first as? QLPreviewView)
        let snapshot = try XCTUnwrap(preview.previewItem as? NSURL) as URL
        XCTAssertNotEqual(snapshot, fixture("deck.pptx"))
        XCTAssertEqual(try Data(contentsOf: snapshot), try Data(contentsOf: fixture("deck.pptx")))
        second.contentView = owner.container
        first.close()
        XCTAssertFalse(preview.shouldCloseWithWindow)
        XCTAssertNotNil(preview.previewItem)
        file.retireContent()
        let removalDeadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: snapshot.path), ContinuousClock.now < removalDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent().path))
        XCTAssertTrue(owner.container.subviews.isEmpty)
    }

    func testRemoteNamesakeNeverReceivesLocalDocumentPreview() async throws {
        let file = await load(fixture("document.docx"), workspace: "ssh:office-test")
        defer { file.retireContent() }
        guard case .unavailable = file.content else { return XCTFail("Must not read the Mac namesake") }
        XCTAssertNil(file.documentPreview)
        XCTAssertFalse(file.canOpenDocumentExternally)
    }

    func testOfficeFilesUseReadOnlyContentRatherThanTextOrUnavailable() async throws {
        for name in ["deck.pptx", "workbook.xlsx"] {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("TestFixtures/Documents/" + name)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            let deadline = ContinuousClock.now + .seconds(10)
            while case .loading = file.content, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            switch file.content {
            case .loading, .unavailable, .text:
                XCTFail("Expected read-only document content for \(name), got \(file.content)")
            default: break
            }
            XCTAssertFalse(file.isDirty)
            file.retireContent()
        }
    }
}

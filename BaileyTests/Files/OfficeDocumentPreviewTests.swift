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

    func testDocumentsFromOutsideTheProjectOpenInExistingTabsWithoutCreatingAProject() async throws {
        let root = try directory()
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let documents = ["document.docx", "deck.pptx", "workbook.xlsx", "document.pdf"].map(fixture)
        XCTAssertEqual(window.openExternalLocalItems(documents), documents)
        XCTAssertTrue(window.projects.isEmpty)
        window.addLocalFolders([root])
        XCTAssertTrue(window.openExternalLocalItems(documents).isEmpty)
        let project = try XCTUnwrap(window.selectedProject)
        XCTAssertEqual(window.projects.count, 1)
        let tabs = project.tabs.compactMap { tab -> FileTab? in
            if case .file(let file) = tab.content { return file }
            return nil
        }
        XCTAssertEqual(Set(tabs.map(\.path)), Set(documents.map(\.path)))
        for (url, expected) in zip(documents, [ReadOnlyDocument.Kind.word, .slides, .workbook, .pdf]) {
            let file = try XCTUnwrap(tabs.first { $0.path == url.path })
            file.loadIfNeeded()
            try? await file.waitForText()
            guard case .document(let document) = file.content else { return XCTFail(url.lastPathComponent) }
            XCTAssertEqual(document.kind, expected)
            XCTAssertFalse(file.offersExternalDocumentFallback)
        }
        XCTAssertTrue(window.openExternalLocalItems(documents).isEmpty)
        XCTAssertEqual(project.tabs.count, documents.count)
        XCTAssertEqual(window.projects.count, 1)
    }

    func testExternalApplicationSelectionKeepsAnotherDefaultAndNeverReturnsBailey() throws {
        let folder = try directory()
        func app(_ name: String, _ identifier: String) throws -> URL {
            let url = folder.appendingPathComponent(name + ".app")
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"],
                format: .xml, options: 0
            )
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        let production = try app("Bailey", "chiimagnus.bailey")
        let development = try app("Bailey Dev", "chiimagnus.bailey.dev")
        let first = try app("Reader", "test.bailey.reader")
        let preferred = try app("Preferred Reader", "test.bailey.preferred")
        let stale = folder.appendingPathComponent("Removed.app")
        let ranked = [stale, development, production, first, preferred]
        XCTAssertEqual(FileTab.externalDocumentApplication(preferred: preferred, alternatives: ranked), preferred)
        for choice in [production, development, stale, nil] {
            XCTAssertEqual(FileTab.externalDocumentApplication(preferred: choice, alternatives: ranked), first)
        }
        XCTAssertNil(FileTab.externalDocumentApplication(preferred: production, alternatives: [stale, development]))
    }

    func testMacroFreePresentationAndWorkbookVariantsUseExistingNativeReaders() async throws {
        let folder = try directory()
        for (suffix, source, originalType, newType, expected) in [
            ("ppsx", "deck.pptx", "presentationml.presentation", "presentationml.slideshow", ReadOnlyDocument.Kind.slides),
            ("potx", "deck.pptx", "presentationml.presentation", "presentationml.template", .slides),
            ("xltx", "workbook.xlsx", "spreadsheetml.sheet", "spreadsheetml.template", .workbook),
            ("dotx", "document.docx", "wordprocessingml.document", "wordprocessingml.template", .word),
        ] {
            let archive = try Archive(data: Data(contentsOf: fixture(source)), accessMode: .read)
            var manifest = Data()
            _ = try archive.extract(try XCTUnwrap(archive["[Content_Types].xml"])) { manifest.append($0) }
            let xml = try XCTUnwrap(String(data: manifest, encoding: .utf8))
            XCTAssertTrue(xml.contains(originalType + ".main+xml"))
            let change = xml.replacingOccurrences(of: originalType + ".main+xml", with: newType + ".main+xml")
            let original = try modifyingPackage(source, ["[Content_Types].xml": Data(change.utf8)])
            let url = folder.appendingPathComponent("范例." + suffix)
            try original.write(to: url)

            let file = await load(url)
            defer { file.retireContent() }
            guard case .document(let document) = file.content else {
                XCTFail("\(suffix) must not require another app")
                continue
            }
            XCTAssertEqual(document.kind, expected)
            file.prepareDocumentPreview()
            if expected == .slides {
                XCTAssertNotNil(file.documentPreview)
                XCTAssertNil(file.xlsxDataPreview)
            } else if expected == .word {
                XCTAssertNotNil(file.wordPreview)
                XCTAssertNil(file.documentPreview)
            } else {
                XCTAssertNil(file.documentPreview)
                let preview = try XCTUnwrap(file.xlsxDataPreview)
                await preview.prepare()?.value
                let workbook = try XCTUnwrap(preview.workbook)
                XCTAssertEqual(workbook.sheets.count, 3)
                let last = try await workbook.readSheet(workbook.sheets[2])
                XCTAssertNotNil(last.cells[.init(row: 16, column: 5)])
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testOfficeVariantsStayExplicitExternalOnlyAndPreserveOriginalBytes() async throws {
        let docx = try Data(contentsOf: fixture("document.docx"))
        let deck = try Data(contentsOf: fixture("deck.pptx"))
        let book = try Data(contentsOf: fixture("workbook.xlsx"))
        let samples = [
            (docx, ["DOCM", "dotm"]),
            (deck, ["pptm", "ppsm", "potm"]),
            (book, ["xlsm", "XLSB", "xltm"]),
            (Data([0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]), ["doc", "dot", "ppt", "pps", "pot", "xls", "xlt"]),
        ]
        let folder = try directory()
        for (bytes, extensions) in samples {
            for suffix in extensions {
                let url = folder.appendingPathComponent("文档样本." + suffix)
                try bytes.write(to: url)
                let file = await load(url)
                defer { file.retireContent() }
                guard case .unavailable = file.content else {
                    XCTFail("\(suffix) must not mount a native renderer or open as text")
                    continue
                }
                file.prepareDocumentPreview()
                XCTAssertTrue(file.offersExternalDocumentFallback, suffix)
                XCTAssertNil(file.wordPreview, suffix)
                XCTAssertNil(file.documentPreview, suffix)
                XCTAssertNil(file.xlsxDataPreview, suffix)
                XCTAssertFalse(file.offersTextEncoding, suffix)
                if file.canOpenDocumentExternally {
                    let accepted = try await file.externalDocumentURL { true }
                    XCTAssertEqual(try Data(contentsOf: accepted), bytes, suffix)
                    XCTAssertEqual(accepted.path, try LocalWorkspaceBackend.readableFile(at: url.path).path)
                }
            }
        }
        XCTAssertFalse(ReadOnlyDocument.isCandidate("/tmp/regular.zip"))
        XCTAssertFalse(ReadOnlyDocument.isCandidate("/tmp/program.xlam"))
    }

    func testWordKeepsItsOwnReadOnlyDocumentAndRetiresOnReplacement() async throws {
        let url = try directory().appendingPathComponent("文档.DOCX")
        let original = try Data(contentsOf: fixture("document.docx"))
        try original.write(to: url)
        let file = await load(url)
        defer { file.retireContent() }
        guard case .document(let document) = file.content else { return XCTFail("Word must open within Bailey") }
        XCTAssertEqual(document.kind, .word)
        XCTAssertFalse(file.offersExternalDocumentFallback)
        XCTAssertNil(file.wordPreview, "Metadata reads must not create the native surface")
        file.prepareDocumentPreview()
        let preview = try XCTUnwrap(file.wordPreview)
        XCTAssertNil(file.documentPreview, "Word does not use the lossy Quick Look renderer")
        XCTAssertFalse(file.offersTextEncoding)
        XCTAssertFalse(file.canPreviewFile)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), original)
        file.refreshWhenSelected()
        try? await file.waitForText()
        XCTAssertTrue(file.wordPreview === preview, "Identical bytes keep the same native owner")

        let broken = try modifyingPackage("document.docx", ["word/document.xml": Data("<w:broken>".utf8)])
        try broken.write(to: url, options: .atomic)
        file.refreshWhenSelected()
        try? await file.waitForText()
        XCTAssertNil(file.wordPreview)
        XCTAssertTrue(file.offersExternalDocumentFallback)
        XCTAssertEqual(try Data(contentsOf: url), broken)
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

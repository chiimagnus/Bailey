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
        try modifyingPackage(Data(contentsOf: fixture(name)), additions)
    }

    private func modifyingPackage(_ data: Data, _ additions: [String: Data]) throws -> Data {
        let original = try Archive(data: data, accessMode: .read)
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

    private func currentMouseEvent(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = [],
                                   in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 100, y: 100),
            modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        NSApp.postEvent(event, atStart: true)
        let mask = NSEvent.EventTypeMask(rawValue: 1 << type.rawValue)
        _ = try XCTUnwrap(NSApp.nextEvent(matching: mask, until: Date(), inMode: .default, dequeue: true))
    }

    func testDocumentContentClickActivatesItsGroupBeforeCheckingNativeInput() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        defer { try? currentMouseEvent(.leftMouseUp, in: window) }
        let surface = DocumentSurface(frame: window.contentView!.bounds)
        window.contentView = surface
        let content = NSView(frame: surface.bounds)
        surface.install(content)
        var active = false
        surface.canFocus = { active }
        surface.onFocused = { active = true }
        try currentMouseEvent(.leftMouseDown, in: window)
        XCTAssertTrue(surface.hitTest(NSPoint(x: 100, y: 100)) === content)
        XCTAssertTrue(active, "An actual first content click must be allowed to activate an inactive group")
        active = false
        surface.onFocused = {}
        XCTAssertNil(surface.hitTest(NSPoint(x: 100, y: 100)), "Rejected or stale activation must not admit native input")
    }

    func testDocumentContextHoverAndOtherWindowHitTestsDoNotActivateContent() throws {
        let bounds = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { window.close(); other.close() }
        defer { try? currentMouseEvent(.leftMouseUp, in: window) }
        let surface = DocumentSurface(frame: bounds)
        window.contentView = surface
        surface.install(NSView(frame: bounds))
        surface.canFocus = { true }
        var requests = 0
        surface.onFocused = { requests += 1 }
        for (type, flags) in [(NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()),
                              (.leftMouseDown, .control), (.mouseMoved, []), (.leftMouseUp, [])] {
            try currentMouseEvent(type, flags: flags, in: window)
            XCTAssertNotNil(surface.hitTest(NSPoint(x: 100, y: 100)))
            XCTAssertEqual(requests, 0)
        }
        try currentMouseEvent(.leftMouseDown, in: other)
        _ = surface.hitTest(NSPoint(x: 100, y: 100))
        XCTAssertEqual(requests, 0, "A hit test while another window handles its click is not an activation")
        try currentMouseEvent(.leftMouseDown, in: window)
        XCTAssertNil(surface.hitTest(NSPoint(x: -20, y: -20)))
        surface.isHidden = true
        XCTAssertNil(surface.hitTest(NSPoint(x: 100, y: 100)))
        XCTAssertEqual(requests, 0)
    }

    func testNativePresentationKeepsItsSingleViewportAndDoesNotFocusDuringResize() async throws {
        let owner = OfficeDocumentPreview(data: try Data(contentsOf: fixture("deck.pptx")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 480),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { owner.retire(); window.close() }
        let root = NSView(frame: window.contentView!.bounds)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 400))
        root.addSubview(editor)
        owner.container.frame = NSRect(x: 100, y: 0, width: 580, height: 480)
        owner.container.autoresizingMask = [.width, .height]
        root.addSubview(owner.container)
        window.contentView = root
        window.makeFirstResponder(editor)
        var requests = 0
        owner.container.onFocused = { requests += 1 }
        owner.prepare()
        let deadline = ContinuousClock.now + .seconds(10)
        while owner.container.subviews.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let preview = try XCTUnwrap(owner.container.subviews.first as? QLPreviewView)
        for size in [NSSize(width: 680, height: 480), .init(width: 900, height: 700), .init(width: 480, height: 800)] {
            window.setContentSize(size)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(owner.container.subviews.count, 1)
            XCTAssertTrue(preview.superview === owner.container)
            XCTAssertEqual(preview.frame, owner.container.bounds)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(requests, 0)
        }
    }

    func testNativeChartsWithEmbeddedValueWorkbooksUseThePresentationTab() async throws {
        for name in ["PPTX/generated-chart.pptx", "PPTX/one-chart.pptx", "PPTX/four-charts.pptx"] {
            let source = try Data(contentsOf: fixture(name))
            let document = try await ReadOnlyDocument.decode(source, path: name)
            XCTAssertEqual(document?.kind, .slides)
            let url = try directory().appendingPathComponent("chart.pptx")
            try source.write(to: url)
            let file = await load(url)
            defer { file.retireContent() }
            file.prepareDocumentPreview()
            XCTAssertNotNil(file.documentPreview)
            XCTAssertNil(file.xlsxDataPreview)
            XCTAssertFalse(file.offersExternalDocumentFallback)
            XCTAssertEqual(try Data(contentsOf: url), source)
        }
    }

    func testChartPackagesDoNotAdmitOtherEmbeddingsOrActiveWorkbookContent() async throws {
        let original = try Data(contentsOf: fixture("PPTX/generated-chart.pptx"))
        let archive = try Archive(data: original, accessMode: .read)
        func part(_ name: String) throws -> Data {
            var bytes = Data()
            _ = try archive.extract(XCTUnwrap(archive[name])) { bytes.append($0) }
            return bytes
        }
        let embeddedPath = "ppt/embeddings/Microsoft_Excel_Sheet1.xlsx"
        let embedded = try part(embeddedPath)
        let nested = try Archive(data: embedded, accessMode: .read)
        func inner(_ name: String) throws -> String {
            var bytes = Data()
            _ = try nested.extract(XCTUnwrap(nested[name])) { bytes.append($0) }
            return try XCTUnwrap(String(data: bytes, encoding: .utf8))
        }
        let manifest = try inner("[Content_Types].xml")
        let worksheet = try inner("xl/worksheets/sheet1.xml")
        let workbook = try inner("xl/workbook.xml")
        let formula = worksheet.replacingOccurrences(of: "</row>", with: #"<c r="Z1"><f>1+1</f><v>2</v></c></row>"#,
                                                      range: worksheet.range(of: "</row>"))
        let named = workbook.replacingOccurrences(of: "</workbook>", with:
            #"<definedNames><definedName name="computed">2+2</definedName></definedNames></workbook>"#)
        let link = #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="remote" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" Target="https://example.invalid/workbook" TargetMode="External"/></Relationships>"#
        let chart = try XCTUnwrap(String(data: part("ppt/charts/chart1.xml"), encoding: .utf8))
        let slideRelations = try XCTUnwrap(String(data: part("ppt/slides/_rels/slide1.xml.rels"), encoding: .utf8))
        let arbitrary = slideRelations.replacingOccurrences(of: "</Relationships>", with:
            #"<Relationship Id="arbitrary" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/package" Target="../embeddings/Microsoft_Excel_Sheet1.xlsx"/></Relationships>"#)
        let outerManifest = try XCTUnwrap(String(data: part("[Content_Types].xml"), encoding: .utf8))
        let outerRelations = try XCTUnwrap(String(data: part("ppt/charts/_rels/chart1.xml.rels"), encoding: .utf8))
        let cases: [[String: Data]] = [
            [embeddedPath: Data("not an XLSX package".utf8)],
            [embeddedPath: try Data(contentsOf: fixture("document.docx"))],
            [embeddedPath: try modifyingPackage(embedded, ["[Content_Types].xml": Data(manifest.replacingOccurrences(
                of: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
                with: "application/vnd.ms-excel.sheet.macroEnabled.main+xml").utf8)])],
            [embeddedPath: try modifyingPackage(embedded, ["xl/worksheets/sheet1.xml": Data(formula.utf8)])],
            [embeddedPath: try modifyingPackage(embedded, ["xl/workbook.xml": Data(named.utf8)])],
            [embeddedPath: try modifyingPackage(embedded, ["xl/worksheets/_rels/sheet1.xml.rels": Data(link.utf8)])],
            ["ppt/charts/chart1.xml": Data(chart.replacingOccurrences(of: #"r:id="rId1""#, with: #"r:id="absent""#).utf8)],
            ["ppt/slides/_rels/slide1.xml.rels": Data(arbitrary.utf8)],
            ["[Content_Types].xml": Data(outerManifest.replacingOccurrences(of:
                "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet\"", with: "application/octet-stream\"").utf8)],
            ["ppt/charts/_rels/chart1.xml.rels": Data(outerRelations.replacingOccurrences(of:
                "../embeddings/Microsoft_Excel_Sheet1.xlsx", with: "../../../outside.xlsx").utf8)]
        ]
        for changes in cases {
            do {
                _ = try await ReadOnlyDocument.decode(modifyingPackage(original, changes), path: "unsafe-chart.pptx")
                XCTFail("Only the chart's bounded, self-contained value workbook may reach native preview")
            } catch { }
        }
    }

    func testEmbeddedChartBudgetsIncludeNestedBytesAndSharedTargetsOnlyOnce() async throws {
        let original = try Data(contentsOf: fixture("PPTX/generated-chart.pptx"))
        let archive = try Archive(data: original, accessMode: .read)
        let path = "ppt/embeddings/Microsoft_Excel_Sheet1.xlsx"
        var embedded = Data()
        _ = try archive.extract(XCTUnwrap(archive[path])) { embedded.append($0) }
        let nested = try Archive(data: embedded, accessMode: .read)
        var manifest = Data()
        _ = try nested.extract(XCTUnwrap(nested["[Content_Types].xml"])) { manifest.append($0) }
        let types = try XCTUnwrap(String(data: manifest, encoding: .utf8)).replacingOccurrences(of: "</Types>", with:
            #"<Default Extension="bin" ContentType="application/octet-stream"/></Types>"#)
        func expanded(_ data: Data) throws -> Int {
            try Archive(data: data, accessMode: .read).reduce(0) { $0 + Int($1.uncompressedSize) }
        }
        func padded(_ length: Int) throws -> (bytes: Data, expanded: Int) {
            let inner = try modifyingPackage(embedded, ["padding.bin": Data(repeating: 0, count: length),
                                                        "[Content_Types].xml": Data(types.utf8)])
            let outer = try modifyingPackage(original, [path: inner])
            return (outer, try expanded(outer) + expanded(inner))
        }
        var padding = ReadOnlyDocument.expandedLimit - (try expanded(original) + expanded(embedded)) - 1_024
        var exact = try padded(padding)
        for _ in 0..<6 where exact.expanded != ReadOnlyDocument.expandedLimit {
            padding += ReadOnlyDocument.expandedLimit - exact.expanded
            exact = try padded(padding)
        }
        XCTAssertEqual(exact.expanded, ReadOnlyDocument.expandedLimit)
        XCTAssertLessThan(exact.bytes.count, ReadOnlyDocument.inputLimit)
        let accepted = try await ReadOnlyDocument.decode(exact.bytes, path: "exact-chart.pptx")
        XCTAssertEqual(accepted?.kind, .slides)
        let over = try padded(padding + 1)
        XCTAssertGreaterThan(over.expanded, ReadOnlyDocument.expandedLimit)
        do {
            _ = try await ReadOnlyDocument.decode(over.bytes, path: "over-chart.pptx")
            XCTFail("Nested expansion must share the outer package budget")
        } catch { }

        let four = try Data(contentsOf: fixture("PPTX/four-charts.pptx"))
        let fourArchive = try Archive(data: four, accessMode: .read)
        func fourPart(_ name: String) throws -> Data {
            var bytes = Data()
            _ = try fourArchive.extract(XCTUnwrap(fourArchive[name])) { bytes.append($0) }
            return bytes
        }
        var entries = Dictionary(uniqueKeysWithValues: (0..<3_300).map { ("count/\($0).bin", Data()) })
        entries["[Content_Types].xml"] = Data(types.utf8)
        let shared = try modifyingPackage(embedded, entries)
        var changes = [path: shared]
        for i in 2...4 {
            let name = "ppt/charts/_rels/chart\(i).xml.rels"
            let rels = try XCTUnwrap(String(data: fourPart(name), encoding: .utf8))
            changes[name] = Data(rels.replacingOccurrences(of: "Microsoft_Excel_Sheet\(i).xlsx",
                                                          with: "Microsoft_Excel_Sheet1.xlsx").utf8)
        }
        let repeated = try await ReadOnlyDocument.decode(modifyingPackage(four, changes), path: "shared-chart.pptx")
        XCTAssertEqual(repeated?.kind, .slides, "The same physical workbook must not be charged four times")
        let members = Dictionary(uniqueKeysWithValues: (0..<2_100).map { ("count/\($0).bin", Data()) })
        let many = try modifyingPackage(embedded, members.merging(["[Content_Types].xml": Data(types.utf8)]) { _, last in last })
        let tooMany = try modifyingPackage(four, [path: many, "ppt/embeddings/Microsoft_Excel_Sheet2.xlsx": many])
        do {
            _ = try await ReadOnlyDocument.decode(tooMany, path: "too-many-chart.pptx")
            XCTFail("Member counts must include distinct nested packages")
        } catch { }
    }

    func testChartRangesStayWithinTheEmbeddedWorkbookWithoutLosingQuotedUnions() async throws {
        let original = try Data(contentsOf: fixture("PPTX/generated-chart.pptx"))
        func member(_ data: Data, _ path: String) throws -> Data {
            let archive = try Archive(data: data, accessMode: .read)
            var bytes = Data()
            _ = try archive.extract(XCTUnwrap(archive[path])) { bytes.append($0) }
            return bytes
        }
        let embeddedPath = "ppt/embeddings/Microsoft_Excel_Sheet1.xlsx"
        let embedded = try member(original, embeddedPath)
        let book = try XCTUnwrap(String(data: member(embedded, "xl/workbook.xml"), encoding: .utf8))
            .replacingOccurrences(of: "</sheets>", with: #"<sheet name="O'Brien, 原始!" sheetId="2" state="hidden" r:id="extra"/></sheets>"#)
        let relations = try XCTUnwrap(String(data: member(embedded, "xl/_rels/workbook.xml.rels"), encoding: .utf8))
            .replacingOccurrences(of: "</Relationships>", with: #"<Relationship Id="extra" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/second.xml"/></Relationships>"#)
        let manifest = try XCTUnwrap(String(data: member(embedded, "[Content_Types].xml"), encoding: .utf8))
            .replacingOccurrences(of: "</Types>", with: #"<Override PartName="/xl/worksheets/second.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>"#)
        let twoSheets = try modifyingPackage(embedded, ["xl/workbook.xml": Data(book.utf8),
            "xl/_rels/workbook.xml.rels": Data(relations.utf8), "[Content_Types].xml": Data(manifest.utf8),
            "xl/worksheets/second.xml": try member(embedded, "xl/worksheets/sheet1.xml")])
        let chart = try XCTUnwrap(String(data: member(original, "ppt/charts/chart1.xml"), encoding: .utf8))
        let first = try XCTUnwrap(chart.range(of: #"(?<=<c:f>).*?(?=</c:f>)"#, options: .regularExpression))
        let valid = ["Sheet1!$A$1", "sheet1!a1:b4", "'O''Brien, 原始!'!$A$1:$B$4",
                     "(Sheet1!A1:A3,'O''Brien, 原始!'!B1:B3)", "Sheet1!A1:A2,C1:C2"]
        for reference in valid {
            let replacement = chart.replacingCharacters(in: first, with: reference)
            let bytes = try modifyingPackage(original, [embeddedPath: twoSheets,
                                                        "ppt/charts/chart1.xml": Data(replacement.utf8)])
            let document = try await ReadOnlyDocument.decode(bytes, path: "local-chart.pptx")
            XCTAssertEqual(document?.kind, .slides, reference)
        }
        for reference in ["[other.xlsx]Sheet1!A1", "'https://example.invalid/book.xlsx'!A1", "Missing!A1",
                          "SUM(Sheet1!A1:A4)", "Sheet1!A0", "Sheet1!XFE1", "Sheet1!A1048577",
                          "'O'Brien, 原始!'!A1", "Sheet1!$$A1", "Sheet1!A1,"] {
            let replacement = chart.replacingCharacters(in: first, with: reference)
            do {
                _ = try await ReadOnlyDocument.decode(modifyingPackage(original, [embeddedPath: twoSheets,
                    "ppt/charts/chart1.xml": Data(replacement.utf8)]), path: "unresolved-chart.pptx")
                XCTFail("A chart range cannot select an external, unknown, or ambiguous source: \(reference)")
            } catch { }
        }
        let cdata = chart.replacingCharacters(in: first, with: "<![CDATA[Sheet1!$A$1]]>")
        let utf16 = cdata.replacingOccurrences(of: "encoding='UTF-8'", with: "encoding='UTF-16'")
            .replacingOccurrences(of: "encoding=\"UTF-8\"", with: "encoding=\"UTF-16\"")
        let utf16Bytes = Data([0xff, 0xfe]) + (try XCTUnwrap(utf16.data(using: .utf16LittleEndian)))
        let document = try await ReadOnlyDocument.decode(modifyingPackage(original, [embeddedPath: twoSheets,
            "ppt/charts/chart1.xml": utf16Bytes]), path: "utf16-chart.pptx")
        XCTAssertEqual(document?.kind, .slides)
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

    func testNativePresentationReleasesItsResponderOnUnmountAndRetirement() async throws {
        let owner = OfficeDocumentPreview(data: try Data(contentsOf: fixture("deck.pptx")))
        let bounds = NSRect(x: 0, y: 0, width: 680, height: 480)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { owner.retire(); window.close() }
        let root = NSView(frame: bounds)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 400))
        root.addSubview(editor)
        owner.container.frame = NSRect(x: 100, y: 0, width: 580, height: 480)
        root.addSubview(owner.container)
        window.contentView = root
        owner.prepare()
        let deadline = ContinuousClock.now + .seconds(10)
        while owner.container.subviews.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let preview = try XCTUnwrap(owner.container.subviews.first as? QLPreviewView)
        XCTAssertTrue(preview.acceptsFirstResponder)
        window.makeFirstResponder(preview)
        XCTAssertTrue(window.firstResponder === preview)
        owner.container.removeFromSuperview()
        XCTAssertFalse(window.firstResponder === preview, "A hidden presentation cannot retain the window's key input")
        root.addSubview(owner.container)
        window.makeFirstResponder(editor)
        owner.prepare()
        XCTAssertTrue(window.firstResponder === editor, "Remounting does not manufacture new focus intent")
        window.makeFirstResponder(preview)
        owner.retire()
        XCTAssertFalse(window.firstResponder === preview, "Closing a presentation must release the native responder")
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

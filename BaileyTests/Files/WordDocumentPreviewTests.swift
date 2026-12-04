import AppKit
import Network
import Synchronization
import WebKit
import XCTest
import ZIPFoundation
@testable import Bailey

@MainActor
final class WordDocumentPreviewTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/" + name)
    }

    private func mount(_ data: Data) async throws -> (WordDocumentPreview, NSWindow, WKWebView) {
        let preview = WordDocumentPreview(data: data)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = preview.container
        window.orderFront(nil)
        preview.prepare()
        do {
            try await waitUntil { preview.isReady || preview.error != nil }
            XCTAssertNil(preview.error)
            let web = try XCTUnwrap(preview.container.subviews.first as? WKWebView)
            return (preview, window, web)
        } catch {
            preview.retire()
            window.close()
            throw error
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "The actual Word render did not finish")
        if !condition() { throw CocoaError(.fileReadUnknown) }
    }

    private func package(body: String, relationships: String = "", extra: [String: Data] = [:]) throws -> Data {
        let archive = try Archive(accessMode: .create)
        let entries: [String: Data] = [
            "[Content_Types].xml": Data(#"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>"#.utf8),
            "_rels/.rels": Data(#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="r1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>"#.utf8),
            "word/document.xml": Data("<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:m=\"http://schemas.openxmlformats.org/officeDocument/2006/math\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><w:body>\(body)<w:sectPr/></w:body></w:document>".utf8),
            "word/_rels/document.xml.rels": Data("<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(relationships)</Relationships>".utf8)
        ].merging(extra) { _, next in next }
        for (name, bytes) in entries {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { offset, length in
                bytes.subdata(in: Int(offset)..<(Int(offset) + length))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    func testRealChinesePagesMathematicsAndEmbeddedImagesAreLoadedBeforeReady() async throws {
        let bytes = try Data(contentsOf: fixture("document.docx"))
        let (preview, window, web) = try await mount(bytes)
        defer { preview.retire(); window.close() }
        XCTAssertNil(preview.limitation, "Ordinary documents must not get a generic warning")
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        let result = try await web.evaluateJavaScript("""
            ({text:document.getElementById('word-document').innerText,
              math:Array.from(document.querySelectorAll('math')).map(e=>e.textContent),
              images:Array.from(document.images).filter(e=>e.complete && e.naturalWidth>0).length})
            """) as? [String: Any]
        let stats = try XCTUnwrap(result)
        let text = try XCTUnwrap(stats["text"] as? String)
        XCTAssertTrue(text.contains("PAGE-1-START 中文段落"))
        XCTAssertTrue(text.contains("PAGE-3-END"))
        let math = try XCTUnwrap(stats["math"] as? [String])
        XCTAssertEqual(math.count, 3)
        XCTAssertTrue(math.allSatisfy { $0.contains("σ") })
        XCTAssertEqual(stats["images"] as? Int, 3)
        XCTAssertEqual(try Data(contentsOf: fixture("document.docx")), bytes)
    }

    func testFractionsAccentsCombinedScriptsAndMatricesRetainTheirNativeMathContent() async throws {
        let body = #"""
            <w:p><w:r><w:t>中文科学文档</w:t></w:r>
              <m:oMath><m:f><m:num><m:r><m:t>F</m:t></m:r></m:num><m:den><m:r><m:t>A</m:t></m:r></m:den></m:f></m:oMath>
              <m:oMath><m:acc><m:accPr><m:chr m:val="̇"/></m:accPr><m:e><m:r><m:t>q</m:t></m:r></m:e></m:acc></m:oMath>
              <m:oMath><m:sSubSup><m:e><m:r><m:t>x</m:t></m:r></m:e><m:sub><m:r><m:t>i</m:t></m:r></m:sub><m:sup><m:r><m:t>2</m:t></m:r></m:sup></m:sSubSup></m:oMath>
              <m:oMath><m:m><m:mr><m:e><m:r><m:t>a</m:t></m:r></m:e><m:e><m:r><m:t>b</m:t></m:r></m:e></m:mr><m:mr><m:e><m:r><m:t>c</m:t></m:r></m:e><m:e><m:r><m:t>d</m:t></m:r></m:e></m:mr></m:m></m:oMath>
            </w:p><w:p><w:r><w:t>MATH-END</w:t></w:r></w:p>
            """#
        let (preview, window, web) = try await mount(package(body: body))
        defer { preview.retire(); window.close() }
        let contents = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('math')).map(e=>e.textContent)") as? [String]
        XCTAssertEqual(contents?.count, 4)
        XCTAssertEqual(contents?[1].unicodeScalars.map(\.value), [0x71, 0x0307], "The q and combining dot must both survive")
        for token in ["F", "A", "x", "i", "2", "a", "b", "c", "d"] {
            XCTAssertTrue(contents?.joined().contains(token) == true, token)
        }
        for tag in ["mfrac", "mover", "msubsup", "mtable"] {
            let count = try await web.evaluateJavaScript("document.querySelectorAll('\(tag)').length") as? Int
            XCTAssertEqual(count, 1, tag)
        }
        let visible = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('math')).every(e=>e.getBoundingClientRect().width>0 && e.getBoundingClientRect().height>0)") as? Bool
        XCTAssertEqual(visible, true)
        let snapshot = try await web.takeSnapshot(configuration: nil)
        let attachment = XCTAttachment(image: snapshot)
        attachment.name = "Word OMML fraction accent script matrix"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPublicShapeFixtureKeepsSupportedDrawingTextAndDisclosesGroups() async throws {
        let (preview, window, web) = try await mount(Data(contentsOf: fixture("word-shapes.docx")))
        defer { preview.retire(); window.close() }
        XCTAssertNotNil(preview.limitation)
        let body = try await web.evaluateJavaScript("document.getElementById('word-document').textContent") as? String
        for token in ["Floating text box", "A square shape with text inside", "An ellipse with text inside", "A group of shapes", "Where some contain text"] {
            XCTAssertTrue(body?.contains(token) == true, token)
        }
        let count = try await web.evaluateJavaScript("document.querySelectorAll('.docx-shape').length") as? Int
        XCTAssertEqual(count, 11)
        let attachment = XCTAttachment(image: try await web.takeSnapshot(configuration: nil))
        attachment.name = "Word supported shapes and grouped-drawing limitation"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMalformedInputFailsAndRetirementCannotRestartPreparation() async throws {
        let preview = WordDocumentPreview(data: Data("not a Word ZIP".utf8))
        preview.prepare()
        try await waitUntil { preview.error != nil }
        XCTAssertFalse(preview.isReady)
        XCTAssertTrue(preview.container.subviews.isEmpty)
        preview.retire()
        preview.prepare()
        XCTAssertTrue(preview.container.subviews.isEmpty)
        let cancelled = WordDocumentPreview(data: try Data(contentsOf: fixture("document.docx")))
        cancelled.prepare()
        cancelled.retire()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(cancelled.container.subviews.isEmpty)
        XCTAssertFalse(cancelled.isReady)
    }

    func testNativeRemountKeepsTheLoadedPageButRetirementUnloadsIt() async throws {
        let (preview, first, web) = try await mount(Data(contentsOf: fixture("document.docx")))
        let second = NSWindow(contentRect: first.frame, styleMask: [.titled], backing: .buffered, defer: false)
        second.isReleasedWhenClosed = false
        defer { preview.retire(); first.close(); second.close() }
        second.contentView = preview.container
        preview.prepare()
        XCTAssertTrue(preview.container.subviews.first === web)
        XCTAssertTrue(preview.isReady)
        let text = try await web.evaluateJavaScript("document.getElementById('word-document').innerText") as? String
        XCTAssertTrue(text?.contains("PAGE-3-END") == true)
        preview.retire()
        XCTAssertTrue(preview.container.subviews.isEmpty)
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        try await Task.sleep(for: .milliseconds(100))
        let cleared = try await web.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertEqual(cleared, "")
    }

    func testWordCannotFetchOrNavigateExternalContentAndAltChunkDoesNotExecute() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let requests = Mutex(0)
        listener.newConnectionHandler = { connection in
            requests.withLock { $0 += 1 }
            connection.cancel()
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await waitUntil { listener.port != nil }
        let endpoint = "http://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)"
        let rels = "<Relationship Id=\"link\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink\" Target=\"\(endpoint)/link\" TargetMode=\"External\"/><Relationship Id=\"chunk\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/aFChunk\" Target=\"chunk.html\"/><Relationship Id=\"image\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"\(endpoint)/image\" TargetMode=\"External\"/>"
        let body = #"<w:p><w:r><w:t>LOCAL-BODY-END</w:t></w:r><w:hyperlink r:id="link"><w:r><w:t>external link</w:t></w:r></w:hyperlink></w:p><w:p><w:r><w:pict xmlns:v="urn:schemas-microsoft-com:vml"><v:shape style="width:24pt;height:24pt"><v:imagedata r:id="image"/></v:shape></w:pict></w:r></w:p><w:altChunk r:id="chunk"/>"#
        let html = "<script>fetch('\(endpoint)/script');window.injected=true</script><img src='\(endpoint)/image'>"
        let (preview, window, web) = try await mount(package(body: body, relationships: rels, extra: ["word/chunk.html": Data(html.utf8)]))
        defer { preview.retire(); window.close() }
        let text = try await web.evaluateJavaScript("document.getElementById('word-document').innerText") as? String
        XCTAssertTrue(text?.contains("LOCAL-BODY-END") == true)
        XCTAssertNotNil(preview.limitation, "Skipped external images and HTML chunks must not disappear silently")
        let injected = try await web.evaluateJavaScript("window.injected === true") as? Bool
        XCTAssertEqual(injected, false)
        _ = try await web.evaluateJavaScript("document.querySelector('a')?.click(); window.location.href='\(endpoint)/navigate'; true")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.url?.absoluteString, "about:blank")
        XCTAssertEqual(requests.withLock { $0 }, 0)
        let control = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(listener.port), using: .tcp)
        control.start(queue: .main)
        defer { control.cancel() }
        try await waitUntil { requests.withLock { $0 } == 1 }
    }
}

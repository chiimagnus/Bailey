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

    private func package(body: String, relationships: String = "", extra: [String: Data] = [:],
                         documentPath: String = "word/document.xml", section: String = "",
                         strict: Bool = false) throws -> Data {
        let archive = try Archive(accessMode: .create)
        let w = strict ? "http://purl.oclc.org/ooxml/wordprocessingml/main" : "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        let m = strict ? "http://purl.oclc.org/ooxml/officeDocument/math" : "http://schemas.openxmlformats.org/officeDocument/2006/math"
        let r = strict ? "http://purl.oclc.org/ooxml/officeDocument/relationships" : "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let partPath = (documentPath as NSString).deletingLastPathComponent
        let partName = (documentPath as NSString).lastPathComponent
        let entries: [String: Data] = [
            "[Content_Types].xml": Data(#"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/\#(documentPath)" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>"#.utf8),
            "_rels/.rels": Data(#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="r1" Type="\#(r)/officeDocument" Target="\#(documentPath)"/></Relationships>"#.utf8),
            documentPath: Data(#"<w:document xmlns:w="\#(w)" xmlns:m="\#(m)" xmlns:r="\#(r)"><w:body>\#(body)<w:sectPr>\#(section)</w:sectPr></w:body></w:document>"#.utf8),
            partPath + "/_rels/" + partName + ".rels": Data(#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\#(relationships)</Relationships>"#.utf8)
        ].merging(extra) { _, next in next }
        for (name, bytes) in entries {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { offset, length in
                bytes.subdata(in: Int(offset)..<(Int(offset) + length))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    func testStrictAndTransitionalWordResolveTheDeclaredMainAndRelatedParts() async throws {
        let body = #"""
            <w:p><w:r><w:t>READ-START</w:t></w:r><w:r><w:footnoteReference w:id="1"/></w:r>
             <w:r><w:endnoteReference w:id="2"/></w:r>
             <m:oMath><m:f><m:num><m:r><m:t>F</m:t></m:r></m:num><m:den><m:r><m:t>A</m:t></m:r></m:den></m:f></m:oMath></w:p>
            <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="3200"/></w:tblGrid><w:tr>
             <w:tc><w:tcPr><w:tcW w:w="3200" w:type="dxa"/></w:tcPr><w:p><w:r><w:t>BODY-CELL</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
            <w:p><w:r><w:t>READ-END</w:t></w:r></w:p>
            """#
        let section = #"<w:headerReference w:type="default" r:id="header"/><w:footerReference w:type="default" r:id="footer"/>"#
        for strict in [false, true] {
            let w = strict ? "http://purl.oclc.org/ooxml/wordprocessingml/main" : "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
            let r = strict ? "http://purl.oclc.org/ooxml/officeDocument/relationships" : "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
            for path in ["word/document.xml", "publication/story.xml"] {
                let directory = (path as NSString).deletingLastPathComponent
                let parts = [
                    ("header", "hdr", "<w:p><w:r><w:t>PAGE-HEADER</w:t></w:r></w:p>"),
                    ("footer", "ftr", "<w:p><w:r><w:t>PAGE-FOOTER</w:t></w:r></w:p>"),
                    ("footnotes", "footnotes", #"<w:footnote w:id="1"><w:p><w:r><w:t>REAL-FOOTNOTE</w:t></w:r></w:p></w:footnote>"#),
                    ("endnotes", "endnotes", #"<w:endnote w:id="2"><w:p><w:r><w:t>REAL-ENDNOTE</w:t></w:r></w:p></w:endnote>"#)
                ]
                let relationships = parts.map { name, _, _ in
                    #"<Relationship Id="\#(name)" Type="\#(r)/\#(name)" Target="\#(name).xml"/>"#
                }.joined()
                let extra = Dictionary(uniqueKeysWithValues: parts.map { name, tag, content in
                    (directory + "/" + name + ".xml", Data(#"<w:\#(tag) xmlns:w="\#(w)">\#(content)</w:\#(tag)>"#.utf8))
                })
                let bytes = try package(body: body, relationships: relationships, extra: extra,
                                        documentPath: path, section: section, strict: strict)
                let validated = try await ReadOnlyDocument.decode(bytes, path: "document.docx")
                let document = try XCTUnwrap(validated)
                XCTAssertEqual(document.kind, .word)
                XCTAssertEqual(document.data, bytes)
                let (preview, window, web) = try await mount(document.data)
                defer { preview.retire(); window.close() }
                XCTAssertNil(preview.limitation)
                let actual = try await web.evaluateJavaScript("""
                    ({
                        header: document.querySelector('header')?.textContent,
                        footer: document.querySelector('footer')?.textContent,
                        body: document.querySelector('article')?.textContent,
                        cell: document.querySelector('td')?.textContent,
                        fraction: document.querySelector('math mfrac')?.textContent,
                        notes: document.getElementById('word-document').textContent
                    })
                    """) as? [String: String]
                let fixture = "strict=\(strict), part=\(path)"
                XCTAssertEqual(actual?["header"], "PAGE-HEADER", fixture)
                XCTAssertEqual(actual?["footer"], "PAGE-FOOTER", fixture)
                XCTAssertEqual(actual?["cell"], "BODY-CELL", fixture)
                XCTAssertEqual(actual?["fraction"], "FA", fixture)
                XCTAssertTrue(actual?["body"]?.hasPrefix("READ-START") == true, fixture)
                XCTAssertTrue(actual?["body"]?.hasSuffix("READ-END") == true, fixture)
                for note in ["REAL-FOOTNOTE", "REAL-ENDNOTE"] {
                    XCTAssertTrue(actual?["notes"]?.contains(note) == true, "\(fixture): \(note)")
                }
            }
        }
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

    func testNestedDrawingGroupPreservesItsTextAndPictureBounds() async throws {
        let source = try Archive(url: fixture("document.docx"), accessMode: .read)
        let entry = try XCTUnwrap(source["word/media/image1.png"])
        var png = Data()
        _ = try source.extract(entry) { png.append($0) }

        let body = #"""
            <w:p xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
                 xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                 xmlns:wpg="http://schemas.microsoft.com/office/word/2010/wordprocessingGroup"
                 xmlns:wps="http://schemas.microsoft.com/office/word/2010/wordprocessingShape"
                 xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
              <w:r><w:drawing><wp:inline><wp:extent cx="2286000" cy="1143000"/>
                <wp:docPr id="1" name="Group"/><a:graphic>
                  <a:graphicData uri="http://schemas.microsoft.com/office/word/2010/wordprocessingGroup"><wpg:wgp>
                    <wpg:cNvGrpSpPr/><wpg:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="2286000" cy="1143000"/>
                      <a:chOff x="0" y="0"/><a:chExt cx="1143000" cy="1143000"/></a:xfrm></wpg:grpSpPr>
                    <wpg:wgp><wpg:cNvGrpSpPr/><wpg:grpSpPr><a:xfrm><a:off x="571500" y="238125"/><a:ext cx="523875" cy="381000"/>
                      <a:chOff x="47625" y="66675"/><a:chExt cx="523875" cy="381000"/></a:xfrm></wpg:grpSpPr>
                      <wps:wsp><wps:spPr><a:xfrm><a:off x="47625" y="66675"/><a:ext cx="523875" cy="381000"/></a:xfrm>
                        <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></wps:spPr>
                        <wps:txbx><w:txbxContent><w:p><w:r><w:rPr><w:sz w:val="24"/></w:rPr><w:t>NESTED</w:t></w:r></w:p></w:txbxContent></wps:txbx>
                        <wps:bodyPr/></wps:wsp>
                    </wpg:wgp>
                    <pic:pic><pic:nvPicPr><pic:cNvPr id="3" name="Grouped image" descr="Grouped image"/><pic:cNvPicPr/></pic:nvPicPr>
                      <pic:blipFill><a:blip r:embed="image"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>
                      <pic:spPr><a:xfrm><a:off x="238125" y="666750"/><a:ext cx="190500" cy="95250"/></a:xfrm>
                        <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic>
                  </wpg:wgp></a:graphicData>
                </a:graphic></wp:inline></w:drawing></w:r>
            </w:p><w:p><w:r><w:t>AFTER-GROUP</w:t></w:r></w:p>
            """#
        let relation = #"<Relationship Id="image" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image.png"/>"#
        let bytes = try package(body: body, relationships: relation, extra: ["word/media/image.png": png])
        let document = try await ReadOnlyDocument.decode(bytes, path: "group.docx")
        let (preview, window, web) = try await mount(XCTUnwrap(document).data)
        defer { preview.retire(); window.close() }
        let geometry = try await web.evaluateJavaScript("""
            (() => {
                const outer = document.querySelector('.docx-shape-group');
                const inner = outer.querySelector('.docx-shape-group');
                const image = outer.querySelector('img');
                const label = inner.querySelector('.docx-shape-text span');
                const group = outer.getBoundingClientRect();
                const box = e => {
                    const b = e.getBoundingClientRect();
                    return [b.left-group.left, b.top-group.top, b.width, b.height];
                };
                return {group:box(outer), nested:box(inner), picture:box(image.closest('foreignObject')),
                        pixels:image.naturalWidth, label:label.textContent, text:box(label),
                        reading:document.querySelector('article').innerText};
            })()
            """) as? [String: Any]
        XCTAssertEqual(geometry?["group"] as? [Double], [0, 0, 240, 120])
        XCTAssertEqual(geometry?["nested"] as? [Double], [120, 25, 110, 40])
        XCTAssertEqual(geometry?["picture"] as? [Double], [50, 70, 40, 10])
        XCTAssertEqual(geometry?["pixels"] as? Int, 500)
        XCTAssertEqual(geometry?["label"] as? String, "NESTED")
        XCTAssertGreaterThan((geometry?["text"] as? [Double])?[3] ?? 0, 10, "Grouped text must actually be readable")
        XCTAssertTrue((geometry?["reading"] as? String)?.hasSuffix("AFTER-GROUP") == true)
    }

    func testWordPreservesUTF16XMLAndRelationshipsWithoutChangingOtherParts() async throws {
        let original = try Data(contentsOf: fixture("document.docx"))
        let source = try Archive(data: original, accessMode: .read)

        for littleEndianBody in [true, false] {
            let copy = try Archive(accessMode: .create)
            for entry in source where entry.type == .file {
                var bytes = Data()
                _ = try source.extract(entry) { bytes.append($0) }
                if entry.path.hasSuffix(".xml") || entry.path.hasSuffix(".rels") {
                    let text = try XCTUnwrap(String(data: bytes, encoding: .utf8)).replacingOccurrences(
                        of: #"^<\?xml[^?]*\?>"#, with: "", options: .regularExpression
                    )
                    let littleEndian = entry.path.hasSuffix(".xml") == littleEndianBody
                    let xml = #"<?xml version="1.0" encoding="UTF-16"?>"# + text
                    bytes = Data(littleEndian ? [0xff, 0xfe] : [0xfe, 0xff])
                    bytes.append(try XCTUnwrap(xml.data(using: littleEndian ? .utf16LittleEndian : .utf16BigEndian)))
                }
                let entryBytes = bytes
                try copy.addEntry(with: entry.path, type: .file, uncompressedSize: Int64(entryBytes.count),
                                  compressionMethod: .deflate) { offset, length in
                    entryBytes.subdata(in: Int(offset)..<(Int(offset) + length))
                }
            }
            let encoded = try XCTUnwrap(copy.data)
            let validated = try await ReadOnlyDocument.decode(encoded, path: "UTF16.docx")
            let document = try XCTUnwrap(validated)
            XCTAssertEqual(document.data, encoded)
            let (preview, window, web) = try await mount(document.data)
            defer { preview.retire(); window.close() }
            XCTAssertNil(preview.limitation)
            let actual = try await web.evaluateJavaScript("""
                ({text:document.getElementById('word-document').innerText,
                  math:[...document.querySelectorAll('math')].map(e=>e.textContent),
                  images:[...document.images].map(e=>e.naturalWidth)})
                """) as? [String: Any]
            let text = try XCTUnwrap(actual?["text"] as? String)
            XCTAssertTrue(text.contains("PAGE-1-START 中文段落"))
            XCTAssertTrue(text.contains("PAGE-3-END"))
            XCTAssertEqual((actual?["math"] as? [String])?.filter { $0.contains("σ") }.count, 3)
            XCTAssertEqual(actual?["images"] as? [Int], [500, 500, 500])
        }
        XCTAssertEqual(try Data(contentsOf: fixture("document.docx")), original)
    }

    func testPageBoundariesFollowTheIncomingSectionAndParagraphBreak() async throws {
        let portrait = #"<w:pgSz w:w="11906" w:h="16838"/>"#
        let landscape = #"<w:pgSz w:w="16838" w:h="11906" w:orient="landscape"/>"#
        let before = #"""
            <w:p><w:pPr><w:sectPr><w:type w:val="nextPage"/><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:pPr>
                 <w:r><w:t>BEFORE</w:t></w:r></w:p>
            """#
        let after = #"<w:p><w:r><w:t>AFTER</w:t></w:r></w:p>"#
        func pages(body: String, section: String) async throws -> [[String]] {
            let bytes = try package(body: body, section: section)
            let validated = try await ReadOnlyDocument.decode(bytes, path: "sections.docx")
            let (preview, window, web) = try await mount(XCTUnwrap(validated).data)
            defer { preview.retire(); window.close() }
            let value = try await web.evaluateJavaScript("""
                [...document.querySelectorAll('section.docx')].map(page => [
                    page.style.width, page.style.minHeight,
                    [...page.querySelectorAll('article p')].map(p=>p.textContent).join('|')
                ])
                """) as? [[String]]
            return try XCTUnwrap(value)
        }
        let portraitPage = ["595.3pt", "841.9pt", "BEFORE"]
        let separate = [portraitPage, ["595.3pt", "841.9pt", "AFTER"]]
        let continuous = [["595.3pt", "841.9pt", "BEFORE|AFTER"]]
        let defaults = try await pages(body: before + after, section: portrait)
        XCTAssertEqual(defaults, separate, "Omitting a section type means start on the next page")
        for type in ["nextPage", "oddPage", "evenPage", "continuous", "nextColumn"] {
            let actual = try await pages(body: before + after, section: #"<w:type w:val="\#(type)"/>"# + portrait)
            XCTAssertEqual(actual, ["continuous", "nextColumn"].contains(type) ? continuous : separate, type)
        }
        let changedPaper = try await pages(body: before + after, section: #"<w:type w:val="continuous"/>"# + landscape)
        XCTAssertEqual(changedPaper, [portraitPage, ["841.9pt", "595.3pt", "AFTER"]])
        let directBreak = #"""
            <w:p><w:pPr><w:pageBreakBefore/></w:pPr><w:r><w:t>BEFORE</w:t></w:r></w:p>
            <w:p><w:pPr><w:pageBreakBefore/></w:pPr><w:r><w:t>AFTER</w:t></w:r></w:p>
            <w:p><w:pPr><w:pageBreakBefore w:val="false"/></w:pPr><w:r><w:t>CONTINUES</w:t></w:r></w:p>
            """#
        let actual = try await pages(body: directBreak, section: portrait)
        XCTAssertEqual(actual, [portraitPage, ["595.3pt", "841.9pt", "AFTER|CONTINUES"]],
                       "The first heading does not create a leading blank page")
    }

    func testCachedWordChartsPaintSeriesAtTheDrawingExtent() async throws {
        let drawingNamespace = "http://schemas.openxmlformats.org/drawingml/2006"
        let rel = #"<Relationship Id="chart" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart" Target="charts/chart.xml"/>"#
        let chart = #"""
            <c:chartSpace xmlns:c="\#(drawingNamespace)/chart" xmlns:a="\#(drawingNamespace)/main">
              <c:chart><c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>Native chart sample</a:t></a:r></a:p></c:rich></c:tx></c:title>
                <c:plotArea><c:barChart><c:barDir val="col"/><c:grouping val="clustered"/><c:ser>
                  <c:idx val="0"/><c:order val="0"/><c:tx><c:v>Confirmed readings</c:v></c:tx>
                  <c:cat><c:strRef><c:strCache><c:ptCount val="2"/><c:pt idx="0"><c:v>ALPHA CHART</c:v></c:pt>
                    <c:pt idx="1"><c:v>BETA CHART</c:v></c:pt></c:strCache></c:strRef></c:cat>
                  <c:val><c:numRef><c:numCache><c:formatCode>General</c:formatCode><c:ptCount val="2"/>
                    <c:pt idx="0"><c:v>17</c:v></c:pt><c:pt idx="1"><c:v>29</c:v></c:pt></c:numCache></c:numRef></c:val>
                </c:ser><c:axId val="101"/><c:axId val="102"/></c:barChart>
                <c:catAx><c:axId val="101"/><c:scaling/><c:axPos val="b"/><c:crossAx val="102"/></c:catAx>
                <c:valAx><c:axId val="102"/><c:scaling/><c:axPos val="l"/><c:crossAx val="101"/></c:valAx></c:plotArea>
                <c:legend><c:legendPos val="b"/></c:legend></c:chart>
            </c:chartSpace>
            """#
        let contentTypes = #"""
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
              <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
              <Default Extension="xlsx" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"/>
              <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
              <Override PartName="/word/charts/chart.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/>
            </Types>
            """#
        let chartRelationships = #"""
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="data"
              Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/package" Target="../embeddings/book.xlsx"/></Relationships>
            """#
        for (width, height, mode) in [(4_500_000, 2_800_000, "inline"), (1_800_000, 1_440_000, "inline"),
                                      (2_700_000, 1_900_000, "table"), (4_500_000, 2_800_000, "floating"),
                                      (4_500_000, 2_800_000, "embedded-workbook")] {
            let kind = mode == "floating" ? "anchor" : "inline"
            let positioning = mode == "floating" ? #"""
                <wp:positionH relativeFrom="page"><wp:posOffset>300000</wp:posOffset></wp:positionH>
                <wp:positionV relativeFrom="page"><wp:posOffset>400000</wp:posOffset></wp:positionV><wp:wrapNone/>
                """# : ""
            let drawing = #"""
                <w:p xmlns:wp="\#(drawingNamespace)/wordprocessingDrawing" xmlns:a="\#(drawingNamespace)/main" xmlns:c="\#(drawingNamespace)/chart">
                  <w:r><w:drawing><wp:\#(kind)>\#(positioning)<wp:extent cx="\#(width)" cy="\#(height)"/><wp:docPr id="9" name="Chart"/>
                    <a:graphic><a:graphicData uri="\#(drawingNamespace)/chart"><c:chart r:id="chart"/></a:graphicData></a:graphic>
                  </wp:\#(kind)></w:drawing></w:r></w:p>
                """#
            let container = mode == "table" ? #"""
                <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="5000"/></w:tblGrid><w:tr><w:tc>\#(drawing)</w:tc></w:tr></w:tbl>
                """# : drawing
            let body = container + #"<w:p><w:r><w:t>AFTER-CHART</w:t></w:r></w:p>"#
            var extra = ["[Content_Types].xml": Data(contentTypes.utf8), "word/charts/chart.xml": Data(chart.utf8)]
            if mode == "embedded-workbook" {
                let externalData = #"""
                    <c:externalData xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" r:id="data">
                      <c:autoUpdate val="0"/>
                    </c:externalData></c:chartSpace>
                    """#
                let wiredChart = chart
                    .replacingOccurrences(of: "<c:strRef>", with: "<c:strRef><c:f>'First 中文'!$A$2:$A$3</c:f>")
                    .replacingOccurrences(of: "<c:numRef>", with: "<c:numRef><c:f>'First 中文'!$B$2:$B$3</c:f>")
                    .replacingOccurrences(of: "</c:chartSpace>", with: externalData)
                extra["word/charts/chart.xml"] = Data(wiredChart.utf8)
                extra["word/charts/_rels/chart.xml.rels"] = Data(chartRelationships.utf8)
                extra["word/embeddings/book.xlsx"] = try Data(contentsOf: fixture("workbook.xlsx"))
            }
            let bytes = try package(body: body, relationships: rel, extra: extra)
            let validated = try await ReadOnlyDocument.decode(bytes, path: "chart.docx")
            XCTAssertEqual(validated?.data, bytes, mode)
            let (preview, window, web) = try await mount(XCTUnwrap(validated, mode).data)
            defer { preview.retire(); window.close() }
            XCTAssertNil(preview.limitation)
            let rendered = try await web.evaluateJavaScript("""
                (() => {
                    const svg = document.querySelector('.docx-chart svg');
                    const {width, height} = svg.getBoundingClientRect();
                    return {width,height,labels:[...svg.querySelectorAll('text')].map(e=>e.textContent),
                            heights:[...svg.querySelectorAll('rect')].map(e=>Number(e.getAttribute('height'))),
                            after:document.querySelector('article:last-of-type').innerText.includes('AFTER-CHART')}
                })()
                """) as? [String: Any]
            let result = try XCTUnwrap(rendered)
            XCTAssertEqual(result["width"] as? Double ?? 0, Double(width) / 9525, accuracy: 0.1, mode)
            XCTAssertEqual(result["height"] as? Double ?? 0, Double(height) / 9525, accuracy: 0.1, mode)
            let labels = try XCTUnwrap(result["labels"] as? [String])
            for token in ["Native chart sample", "ALPHA CHART", "BETA CHART", "Confirmed readings"] {
                XCTAssertTrue(labels.contains(token), token)
            }
            let bars = try XCTUnwrap(result["heights"] as? [Double])
            XCTAssertGreaterThanOrEqual(bars.count, 2)
            if bars.count >= 2 { XCTAssertEqual(bars[0] / bars[1], 17.0 / 29, accuracy: 0.001) }
            XCTAssertEqual(result["after"] as? Bool, true)
        }
    }

    func testSectionHeadersAndFootersInheritOnlyTheRequestedPageType() async throws {
        let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        func refs(_ type: String, _ slot: String) -> String {
            ["header", "footer"].map { #"<w:\#($0)Reference r:id="\#($0)-\#(slot)" w:type="\#(type)"/>"# }.joined()
        }
        func section(_ start: Int, _ references: String, titlePage: Bool = false) -> String {
            #"""
            \#(references)<w:type w:val="nextPage"/><w:pgSz w:w="11906" w:h="16838"/>
            <w:pgNumType w:start="\#(start)"/>\#(titlePage ? "<w:titlePg/>" : "")
            """#
        }
        func paragraph(_ name: String, sectionEnd: String? = nil, breakAfter: Bool = false) -> String {
            let properties = sectionEnd.map { "<w:pPr><w:sectPr>\($0)</w:sectPr></w:pPr>" } ?? ""
            let pageBreak = breakAfter ? #"<w:r><w:br w:type="page"/></w:r>"# : ""
            return #"<w:p>\#(properties)<w:r><w:t>\#(name)</w:t></w:r>\#(pageBreak)</w:p>"#
        }
        let body = [
            paragraph("A1", breakAfter: true), paragraph("A2", breakAfter: true),
            paragraph("A3", sectionEnd: section(1, refs("default", "body"), titlePage: true)),
            paragraph("B1", breakAfter: true), paragraph("B2", breakAfter: true),
            paragraph("B3", sectionEnd: section(5, refs("first", "cover") + refs("even", "even"), titlePage: true)),
            paragraph("C1", breakAfter: true),
            paragraph("C2", sectionEnd: section(7, #"<w:footerReference r:id="footer-empty" w:type="default"/>"#)),
            paragraph("D1")
        ].joined()
        let lastSection = section(2, "", titlePage: true)
        var relationship = ""
        var extra = [String: Data]()
        for (kind, tag) in [("header", "hdr"), ("footer", "ftr")] {
            for slot in ["body", "cover", "even", "empty"] where kind != "header" || slot != "empty" {
                let id = "\(kind)-\(slot)"
                let text = slot == "empty" ? "" : id
                let xml = #"<w:\#(tag) xmlns:w="\#(w)">\#(paragraph(text))</w:\#(tag)>"#
                extra["word/\(id).xml"] = Data(xml.utf8)
                relationship += #"<Relationship Id="\#(id)" Type="\#(r)/\#(kind)" Target="\#(id).xml"/>"#
            }
        }
        for even in ["1", "false", nil] {
            var entries = extra
            var relationships = relationship
            if let even {
                let xml = #"<w:settings xmlns:w="\#(w)"><w:evenAndOddHeaders w:val="\#(even)"/></w:settings>"#
                entries["word/settings.xml"] = Data(xml.utf8)
                relationships += #"<Relationship Id="settings" Type="\#(r)/settings" Target="settings.xml"/>"#
            }
            let bytes = try package(body: body, relationships: relationships, extra: entries, section: lastSection)
            let validated = try await ReadOnlyDocument.decode(bytes, path: "sections.docx")
            let (preview, window, web) = try await mount(XCTUnwrap(validated).data)
            defer { preview.retire(); window.close() }
            let rendered = try await web.evaluateJavaScript("""
                [...document.querySelectorAll('section.docx')].map(p => ['header','article','footer']
                    .map(tag => p.querySelector(tag)?.textContent.trim() ?? '(missing)'))
                """) as? [[String]]
            let evenPages = even == "1"
            XCTAssertNil(preview.limitation)
            XCTAssertEqual(rendered, [
                ["(missing)", "A1", "(missing)"],
                evenPages ? ["(missing)", "A2", "(missing)"] : ["header-body", "A2", "footer-body"],
                ["header-body", "A3", "footer-body"],
                ["header-cover", "B1", "footer-cover"],
                evenPages ? ["header-even", "B2", "footer-even"] : ["header-body", "B2", "footer-body"],
                ["header-body", "B3", "footer-body"],
                ["header-body", "C1", ""],
                evenPages ? ["header-even", "C2", "footer-even"] : ["header-body", "C2", ""],
                ["header-cover", "D1", "footer-cover"]
            ], "evenAndOddHeaders=\(even ?? "unspecified")")
        }
    }

    func testPageFieldsReadKnownSavedPaginationWithoutChangingOtherCachedResults() async throws {
        let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let pr = "http://schemas.openxmlformats.org/package/2006/relationships"
        let style = #"<w:r><w:rPr><w:b/></w:rPr><w:t>99</w:t></w:r>"#
        func simple(_ code: String, _ cache: String, locked: Bool = false) -> String {
            #"<w:fldSimple w:instr="\#(code)" w:fldLock="\#(locked ? 1 : 0)">\#(cache)</w:fldSimple>"#
        }
        func complex(_ code: String, locked: Bool = false) -> String {
            #"""
            <w:r><w:fldChar w:fldCharType="begin" w:fldLock="\#(locked ? 1 : 0)"/></w:r>
            <w:r><w:instrText>\#(code)</w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>
            \#(style)<w:r><w:fldChar w:fldCharType="end"/></w:r>
            """#
        }
        func p(_ text: String, _ field: String) -> String {
            #"<w:p><w:r><w:t>\#(text):</w:t></w:r>\#(field)</w:p>"#
        }
        let rows = [
            p("SIMPLE", simple("PAGE", style)), p("COMPLEX", complex(#"PAGE \* MERGEFORMAT"#)),
            p("FIXED SIMPLE", simple("PAGE", style, locked: true)), p("FIXED COMPLEX", complex("PAGE", locked: true)),
            p("ROMAN", simple(#"PAGE \* ROMAN"#, #"<w:r><w:t>IV</w:t></w:r>"#)),
            p("TOTAL", simple("NUMPAGES", style)), p("REF", simple("PAGEREF place", style))
        ].joined()
        let footer = #"<w:ftr xmlns:w="\#(w)">\#(rows)</w:ftr>"#
        let relation = #"<Relationship Id="foot" Type="\#(r)/footer" Target="footer.xml"/>"#
        let pageBreak = #"<w:p><w:r><w:br w:type="page"/></w:r></w:p>"#
        let firstSection = #"""
            <w:footerReference w:type="default" r:id="foot"/><w:type w:val="nextPage"/><w:pgNumType w:start="4"/>
            """#
        let firstBody = p("BODY", simple("PAGE", style)) + pageBreak
            + #"<w:p><w:pPr><w:sectPr>\#(firstSection)</w:sectPr></w:pPr><w:r><w:t>A2</w:t></w:r></w:p>"#
        let body = firstBody + p("BODY", simple("PAGE", style)) + pageBreak + p("END", simple("PAGE", style))
        for (storedPages, format, sectionBreak) in [
            (4, "decimal", "nextPage"), (4, "upperRoman", "nextPage"),
            (5, "decimal", "nextPage"), (nil, "decimal", "nextPage"), (4, "decimal", "evenPage")
        ] {
            var extra = ["word/footer.xml": Data(footer.utf8)]
            if let storedPages {
                let roots = #"""
                    <Relationships xmlns="\#(pr)"><Relationship Id="root" Type="\#(r)/officeDocument" Target="word/document.xml"/>
                    <Relationship Id="app" Type="\#(r)/extended-properties" Target="docProps/app.xml"/></Relationships>
                    """#
                extra["_rels/.rels"] = Data(roots.utf8)
                extra["docProps/app.xml"] = Data(#"""
                    <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
                    <Pages>\#(storedPages)</Pages></Properties>
                    """#.utf8)
            }
            let lastSection = #"<w:type w:val="\#(sectionBreak)"/><w:pgNumType w:start="9" w:fmt="\#(format)"/>"#
            let bytes = try package(body: body, relationships: relation, extra: extra, section: lastSection)
            let validated = try await ReadOnlyDocument.decode(bytes, path: "page-fields.docx")
            let (preview, window, web) = try await mount(XCTUnwrap(validated).data)
            defer { preview.retire(); window.close() }
            let rendered = try await web.evaluateJavaScript("""
                ({ footers: [...document.querySelectorAll('section.docx > footer')].map(p => [...p.querySelectorAll('p')].map(r => r.textContent.trim())),
                   bold: [...document.querySelectorAll('section.docx > footer')].map(p => p.querySelector('p span:last-child')?.style.fontWeight),
                   bodies: document.querySelector('#word-document').innerText.match(/BODY:99|END:99/g) })
                """) as? [String: Any]
            let numbers: [Int]
            if storedPages != 4 || sectionBreak == "evenPage" {
                numbers = [99, 99, 99, 99]
            } else {
                numbers = format == "decimal" ? [4, 5, 9, 10] : [4, 5, 99, 99]
            }
            XCTAssertEqual(rendered?["footers"] as? [[String]], numbers.map {
                ["SIMPLE:\($0)", "COMPLEX:\($0)", "FIXED SIMPLE:99", "FIXED COMPLEX:99", "ROMAN:IV", "TOTAL:99", "REF:99"]
            })
            XCTAssertEqual(rendered?["bold"] as? [String], Array(repeating: "bold", count: 4))
            XCTAssertEqual(rendered?["bodies"] as? [String], ["BODY:99", "BODY:99", "END:99"])
        }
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

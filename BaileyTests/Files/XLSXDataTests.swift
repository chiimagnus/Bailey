import XCTest
import ZIPFoundation
@testable import Bailey

@MainActor final class XLSXDataTests: XCTestCase {
    func testWorkbookOrderVisibilityAndRelationshipsUseOrdinarySheetIdentity() async throws {
        let workbook = try await book(package())
        XCTAssertEqual(workbook.sheets.map(\.name), ["第二张", "第一张"])
        XCTAssertEqual(workbook.sheets.map(\.id), [17, 4])
        let sheet = try await workbook.readSheet(workbook.sheets[1])
        XCTAssertEqual(sheet.cells[.init(row: 2, column: 1)], .text("真正的第二项"))
        let other = try await book(package(date1904: true))
        XCTAssertNotEqual(other.sheets[1], workbook.sheets[1])
        do {
            _ = try await other.readSheet(workbook.sheets[1])
            XCTFail("A sheet ID is not global across documents")
        } catch let error as XLSXDataError { XCTAssertEqual(error, .malformed) }
    }

    func testExactValuesDistinguishTextEmptyFormulaAndMissing() async throws {
        let workbook = try await book(package())
        let sheet = try await workbook.readSheet(workbook.sheets[0])
        func value(_ column: Int) -> XLSXValue? { sheet.cells[.init(row: 1, column: column)] }
        XCTAssertEqual(value(1), .text(" 前后  "))
        XCTAssertEqual(value(2), .text("富 文 "))
        XCTAssertEqual(value(3), .text(""))
        XCTAssertEqual(value(4), .text(" 内联\n下一行 "))
        XCTAssertEqual(value(5), .text("内联富文字"))
        XCTAssertEqual(value(6), .number("9007199254740993"))
        XCTAssertEqual(value(7), .boolean(false))
        XCTAssertEqual(value(8), .error("#DIV/0!"))
        XCTAssertEqual(value(9), .number("3"))
        XCTAssertEqual(value(10), .formulaWithoutResult)
        XCTAssertEqual(value(11), .text(""))
        XCTAssertNil(value(12))
        XCTAssertEqual(value(17), .number("-0"))
        XCTAssertEqual(value(18), .number("1.234e+32"))
        XCTAssertEqual(value(19), .text("甲\r乙 _x0020_"))
        XCTAssertEqual(sheet.cells[.init(row: 3, column: 2)], .text("合并锚点"))
        XCTAssertNil(sheet.cells[.init(row: 3, column: 3)])
        XCTAssertNil(sheet.cells[.init(row: 4, column: 2)])
        XCTAssertEqual(sheet.cells[.init(row: 1_048_576, column: 16_384)], .text("稀疏末格"))
        XCTAssertEqual(sheet.cells.count, 21)
    }

    func testBothDateEpochsAndLeapDayPreserveRawSerial() async throws {
        for date1904 in [false, true] {
            let workbook = try await book(package(date1904: date1904))
            let sheet = try await workbook.readSheet(workbook.sheets[0])
            func date(_ column: Int, _ raw: String, _ standard: String, _ alternate: String) {
                XCTAssertEqual(sheet.cells[.init(row: 1, column: column)],
                               .date(raw: raw, text: date1904 ? alternate : standard))
            }
            date(13, "59", "1900-02-28", "1904-02-29")
            date(14, "60", "1900-02-29", "1904-03-01")
            date(15, "61", "1900-03-01", "1904-03-02")
            date(16, "0.5", "12:00:00", "12:00:00")
            XCTAssertEqual(sheet.cells[.init(row: 3, column: 5)], .number("45123"))
        }
    }

    func testBadRowsValuesAndCoordinatesDoNotBecomePartialTables() async throws {
        for cells in [
            #"<c r="A1"><v>2</v></c><c r="A1"><v>3</v></c>"#,
            #"<c r="XFE1"><v>2</v></c>"#,
            #"<c r="XFD1048577"><v>2</v></c>"#,
            #"<c r="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA1"><v>2</v></c>"#,
            #"<c r="A2"><v>2</v></c>"#,
            #"<c r="A1" t="s"><v>77</v></c>"#,
            #"<c r="A1" t="b"><v>35</v></c>"#,
            #"<c r="A1"><v>3.2oops</v></c>"#,
            #"<c r="A1" s="900"><v>2</v></c>"#,
            #"<c r="A1"><v>2</v><v>3</v></c>"#,
            #"<c><v>2</v></c>"#
        ] {
            do {
                let workbook = try await book(package(rows: #"<row r="1">"# + cells + "</row>"))
                _ = try await workbook.readSheet(workbook.sheets[0])
                XCTFail("Ambiguous value or coordinate: \(cells)")
            } catch { }
        }
    }

    func testForeignAndAmbiguousRelationsAreRejected() async throws {
        for fixture in [
            try package(extraRelation: relation("out", "externalLink", "https://example.invalid/remote.xlsx", external: true)),
            try package(extraRelation: relation("out", "worksheet", "../../outside.xml")),
            try package(extraRelation: relation("first", "worksheet", "sheets/two.xml")),
            try package(rows: "<row><c></row>")
        ] {
            do {
                let workbook = try await book(fixture)
                _ = try await workbook.readSheet(workbook.sheets[0])
                XCTFail("A corrupt or foreign package must not be decoded")
            } catch { }
        }
    }

    func testEmptyOrdinarySheetDiffersFromChartsAndHiddenSheets() async throws {
        let workbook = try await book(package(rows: ""))
        let data = try await workbook.readSheet(workbook.sheets[0])
        XCTAssertTrue(data.cells.isEmpty)
        do {
            _ = try await book(package(visible: false))
            XCTFail("Charts and hidden sheets are not an empty ordinary table")
        } catch let error as XLSXDataError { XCTAssertEqual(error, .noVisibleWorksheet) }
    }

    func testProductionFixtureAndTabRetirementUseTheAcceptedVersion() async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TestFixtures/Documents/workbook.xlsx")
        let original = try Data(contentsOf: fixture)
        let book = try await book(original)
        XCTAssertEqual(book.sheets.count, 3)
        let third = try await book.readSheet(book.sheets[2])
        XCTAssertEqual(third.cells.count, 2)
        XCTAssertNotNil(third.cells[.init(row: 16, column: 5)])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("fixture.xlsx")
        let second = root.appendingPathComponent("replacement.xlsx")
        try original.write(to: first)
        let updated = try package(date1904: true)
        try updated.write(to: second)
        let tab = FileTab(path: first.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        tab.loadIfNeeded()
        _ = try? await tab.waitForText()
        let retired = try XCTUnwrap(tab.prepareWorkbookData())
        let oldTask = retired.prepare()
        tab.updatePath(second.path)
        await oldTask?.value
        XCTAssertNil(retired.workbook)
        XCTAssertNil(retired.sheet)
        XCTAssertFalse(retired.isLoading)
        XCTAssertNil(retired.prepare())
        _ = try? await tab.waitForText()
        let current = try XCTUnwrap(tab.prepareWorkbookData())
        await current.prepare()?.value
        let liveBook = try XCTUnwrap(current.workbook)
        XCTAssertTrue(liveBook.date1904)
        XCTAssertEqual(current.sheet?.sheet.name, "第二张")
        let superseded = current.prepare(liveBook.sheets[1])
        let winner = current.prepare(liveBook.sheets[0])
        await superseded?.value
        await winner?.value
        XCTAssertEqual(current.sheet?.sheet, liveBook.sheets[0])
        XCTAssertFalse(current.isLoading)
        tab.retireContent()
        XCTAssertNil(current.sheet)
        XCTAssertNil(tab.xlsxDataPreview)
        XCTAssertEqual(try Data(contentsOf: first), original)
        XCTAssertEqual(try Data(contentsOf: second), updated)
    }

    func testTextLimitChecksActualUTF16LengthRatherThanASCIIBytes() async throws {
        for length in [XLSXPackage.textLimit - 1, XLSXPackage.textLimit, XLSXPackage.textLimit + 1] {
            let text = String(repeating: "样", count: length)
            let rows = #"<row r="1"><c r="A1" t="inlineStr"><is><t>"# + text + "</t></is></c></row>"
            let workbook = try await book(package(rows: rows))
            do {
                let sheet = try await workbook.readSheet(workbook.sheets[0])
                XCTAssertLessThanOrEqual(length, XLSXPackage.textLimit)
                XCTAssertEqual(sheet.cells[.init(row: 1, column: 1)]?.displayText, text)
            } catch let error as XLSXDataError {
                XCTAssertEqual(length, XLSXPackage.textLimit + 1)
                XCTAssertEqual(error, .limit)
            }
        }
    }

    func testDepthAndPartLimitsCheckBeforeDecoderAllocation() async throws {
        let depth = XLSXPackage.depthLimit
        for count in [depth - 3, depth - 2, depth - 1] {
            let rows = String(repeating: "<fixture>", count: count) + String(repeating: "</fixture>", count: count)
            let workbook = try await book(package(rows: rows))
            do {
                let sheet = try await workbook.readSheet(workbook.sheets[0])
                XCTAssertLessThanOrEqual(count + 2, depth)
                XCTAssertTrue(sheet.cells.isEmpty)
            } catch let error as XLSXDataError {
                XCTAssertEqual(count + 2, depth + 1)
                XCTAssertEqual(error, .limit)
            }
        }

        let content = #"<row r="1"><c r="A1"><v>42</v></c></row>"#
        let markupBytes = worksheet(content).utf8.count
            + #"<mergeCells count="1"><mergeCell ref="B3:D4"/></mergeCells>"#.utf8.count
        let block = "<!--" + String(repeating: "x", count: 8_185) + "-->"
        for size in [XLSXPackage.partByteLimit - 1, XLSXPackage.partByteLimit, XLSXPackage.partByteLimit + 1] {
            let payload = size - markupBytes
            let rows = content + String(repeating: block, count: payload / 8_192)
                + String(repeating: " ", count: payload % 8_192)
            let data = try package(rows: rows)
            let archive = try Archive(data: data, accessMode: .read)
            XCTAssertEqual(archive["custom/sheets/first.xml"]?.uncompressedSize, UInt64(size))
            let workbook = try await book(data)
            do {
                let sheet = try await workbook.readSheet(workbook.sheets[0])
                XCTAssertLessThanOrEqual(size, XLSXPackage.partByteLimit)
                XCTAssertEqual(sheet.cells[.init(row: 1, column: 1)], .number("42"))
            } catch let error as XLSXDataError {
                XCTAssertEqual(size, XLSXPackage.partByteLimit + 1)
                XCTAssertEqual(error, .limit)
            }
        }
    }

    func testPhysicalCellAndElementLimitsIncludeTheirExactBoundary() async throws {
        let cellLimit = XLSXPackage.cellLimit
        for count in [cellLimit - 1, cellLimit, cellLimit + 1] {
            let cells = (1...count).map { row in
                #"<row r="\#(row)"><c r="A\#(row)"><v>9</v></c></row>"#
            }.joined()
            let workbook = try await book(package(rows: cells))
            do {
                let table = try await workbook.readSheet(workbook.sheets[0])
                XCTAssertLessThanOrEqual(count, cellLimit)
                XCTAssertEqual(table.cells.count, count)
                XCTAssertEqual(table.cells[.init(row: count, column: 1)], .number("9"))
            } catch let error as XLSXDataError {
                XCTAssertEqual(count, cellLimit + 1)
                XCTAssertEqual(error, .limit)
            }
        }

        // The worksheet, dimension, sheetData, mergeCells and mergeCell contribute five elements.
        let limit = XLSXPackage.elementLimit
        for count in [limit - 1, limit, limit + 1] {
            let workbook = try await book(package(rows: String(repeating: "<w/>", count: count - 5)))
            do {
                let table = try await workbook.readSheet(workbook.sheets[0])
                XCTAssertLessThanOrEqual(count, limit)
                XCTAssertTrue(table.cells.isEmpty)
            } catch let error as XLSXDataError {
                XCTAssertEqual(count, limit + 1)
                XCTAssertEqual(error, .limit)
            }
        }
    }

    func testInheritedStyleAndFormulaWithoutExplicitCachedResult() async throws {
        let rows = #"""
        <row r="1">
          <c r="A1" s="5"><v>61</v></c>
          <c r="B1"><f t="shared" ref="B1:C1" si="0" ca="true">A1</f><v>61</v></c>
          <c r="C1"><f t="shared" si="0"/><v/></c>
        </row>
        """#
        let workbook = try await book(package(rows: rows))
        let table = try await workbook.readSheet(workbook.sheets[0])
        XCTAssertEqual(table.cells[.init(row: 1, column: 1)], .date(raw: "61", text: "1900-03-01"))
        XCTAssertEqual(table.cells[.init(row: 1, column: 2)], .number("61"))
        XCTAssertEqual(table.cells[.init(row: 1, column: 3)], .formulaWithoutResult)
    }

    func testEarlyEndOfArchiveEnumerationCannotAcceptPartialWorkbook() async throws {
        var data = try package()
        let footer = try XCTUnwrap(data.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards)).lowerBound
        // The EOCD now advertises one more member than was physically parsed.
        data[footer + 8] += 1
        data[footer + 10] += 1
        do {
            let workbook = try await book(data)
            _ = try await workbook.readSheet(workbook.sheets[0])
            XCTFail("ZIP iterator exhaustion must not masquerade as archive completeness")
        } catch { }
    }

    func testSmallZIP64AndOrdinaryCommentsRemainReadable() async throws {
        let original = try package()
        let signature = Data([0x50, 0x4b, 0x05, 0x06])
        let footer = try XCTUnwrap(original.range(of: signature, options: .backwards)).lowerBound
        var ordinaryWithComment = original
        let comment = Data("注释不属于单元格".utf8)
        ordinaryWithComment[footer + 20] = UInt8(comment.count)
        ordinaryWithComment.append(comment)
        let ordinaryBook = try await book(ordinaryWithComment)
        XCTAssertEqual(ordinaryBook.sheets.map(\.id), [17, 4])

        func append(_ value: UInt64, in bytes: Int, to buffer: inout Data) {
            for i in 0..<bytes { buffer.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
        }
        let count = UInt64(original[footer + 10])
        var extended = Data(original[..<footer])
        append(0x0606_4b50, in: 4, to: &extended)
        append(44, in: 8, to: &extended)
        append(45, in: 2, to: &extended)
        append(45, in: 2, to: &extended)
        append(0, in: 8, to: &extended)
        append(count, in: 8, to: &extended)
        append(count, in: 8, to: &extended)
        for start in [footer + 12, footer + 16] {
            extended.append(contentsOf: original[start..<(start + 4)])
            append(0, in: 4, to: &extended)
        }
        append(0x0706_4b50, in: 4, to: &extended)
        append(0, in: 4, to: &extended)
        append(UInt64(footer), in: 8, to: &extended)
        append(1, in: 4, to: &extended)
        var tail = Data(original[footer...])
        for offset in 8..<20 { tail[tail.startIndex + offset] = 255 }
        extended.append(tail)
        let xlsx64 = try await book(extended)
        let first = try await xlsx64.readSheet(xlsx64.sheets[0])
        XCTAssertEqual(first.cells[.init(row: 1, column: 6)], .number("9007199254740993"))
    }

    private func book(_ data: Data) async throws -> XLSXWorkbook {
        let decoded = try await ReadOnlyDocument.decode(data, path: "读取.xlsx")
        return try await XLSXWorkbook.read(XCTUnwrap(decoded))
    }

    private let sheetNS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private let relationshipNS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private let packageRel = "http://schemas.openxmlformats.org/package/2006/relationships"
    private let type = "application/vnd.openxmlformats-officedocument.spreadsheetml."

    private func relation(_ id: String, _ kind: String, _ path: String, external: Bool = false) -> String {
        #"<Relationship Id="\#(id)" Type="\#(relationshipNS)/\#(kind)" Target="\#(path)"\#(external ? #" TargetMode="External""# : "")/>"#
    }

    private func worksheet(_ body: String) -> String {
        #"<worksheet xmlns="\#(sheetNS)"><dimension ref="A1:XFD1048576"/><sheetData>\#(body)</sheetData></worksheet>"#
    }

    private func package(date1904: Bool = false, visible: Bool = true, rows: String? = nil,
                         extraRelation: String = "") throws -> Data {
        let index = ["sheets/first.xml", "sheets/two.xml", "hidden.xml", "veryhidden.xml"].map {
            #"<Override PartName="/custom/\#($0)" ContentType="\#(type)worksheet+xml"/>"#
        }.joined()
        let state = visible ? "visible" : "hidden"
        let first = worksheet(rows ?? Self.cells)
            .replacingOccurrences(of: "</worksheet>", with: #"<mergeCells count="1"><mergeCell ref="B3:D4"/></mergeCells></worksheet>"#)
        let relationships = [
            relation("chart", "chartsheet", "chart.xml"), relation("second", "worksheet", "/custom/sheets/two.xml"),
            relation("deep", "worksheet", "veryhidden.xml"), relation("hidden", "worksheet", "hidden.xml"),
            relation("first", "worksheet", "sheets/first.xml"), relation("strings", "sharedStrings", "../parts/strings.xml"),
            relation("format", "styles", "layout.xml"), extraRelation
        ].joined()
        let members = [
            "[Content_Types].xml": #"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Override PartName="/custom/pkg.xml" ContentType="\#(type)sheet.main+xml"/>\#(index)</Types>"#,
            "_rels/.rels": #"<Relationships xmlns="\#(packageRel)">\#(relation("root", "officeDocument", "/custom/pkg.xml"))</Relationships>"#,
            "custom/_rels/pkg.xml.rels": #"<Relationships xmlns="\#(packageRel)">\#(relationships)</Relationships>"#,
            "custom/pkg.xml": #"""
            <workbook xmlns="\#(sheetNS)" xmlns:office="\#(relationshipNS)"><workbookPr date1904="\#(date1904 ? 1 : 0)"/><sheets>
            <sheet name="第二张" sheetId="17" state="\#(state)" office:id="first"/>
            <sheet name="第一张" sheetId="4" state="\#(state)" office:id="second"/>
            <sheet name="隐藏" sheetId="8" state="hidden" office:id="hidden"/>
            <sheet name="深藏" sheetId="9" state="veryHidden" office:id="deep"/>
            <sheet name="图表" sheetId="3" office:id="chart"/></sheets></workbook>
            """#,
            "parts/strings.xml": #"<sst xmlns="\#(sheetNS)"><si><t xml:space="preserve"> 前后  </t></si><si><r><t>富</t></r><r><t xml:space="preserve"> 文 </t></r></si><si><t></t></si></sst>"#,
            "custom/layout.xml": #"<styleSheet xmlns="\#(sheetNS)"><numFmts><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/><numFmt numFmtId="165" formatCode="[&gt;=3]yyyy;0"/></numFmts><cellStyleXfs><xf numFmtId="14"/></cellStyleXfs><cellXfs><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="164"/><xf numFmtId="21"/><xf numFmtId="165"/><xf xfId="0"/></cellXfs></styleSheet>"#,
            "custom/chart.xml": #"<chartsheet xmlns="\#(sheetNS)"/>"#,
            "custom/hidden.xml": worksheet(""), "custom/veryhidden.xml": worksheet(""),
            "custom/sheets/first.xml": first,
            "custom/sheets/two.xml": worksheet(#"<row r="2"><c r="A2" t="inlineStr"><is><t>真正的第二项</t></is></c></row>"#)
        ]
        let archive = try Archive(accessMode: .create)
        for (path, xml) in members {
            let bytes = Data(xml.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count),
                                 compressionMethod: .deflate) { offset, count in
                bytes.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    private static let cells = #"""
    <row r="1">
    <c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c>
    <c r="D1" t="inlineStr"><is><t xml:space="preserve"> 内联&#10;下一行 </t></is></c>
    <c r="E1" t="inlineStr"><is><r><t>内联</t></r><r><t>富文字</t></r></is></c>
    <c r="F1"><v>9007199254740993</v></c><c r="G1" t="b"><v>0</v></c><c r="H1" t="e"><v>#DIV/0!</v></c>
    <c r="I1"><f>1+2</f><v>3</v></c><c r="J1"><f>1+3</f></c><c r="K1" t="str"><f>""</f><v></v></c><c r="L1"/>
    <c r="M1" s="1"><v>59</v></c><c r="N1" s="1"><v>60</v></c><c r="O1" s="2"><v>61</v></c>
    <c r="P1" s="3"><v>0.5</v></c><c r="Q1"><v>-0</v></c><c r="R1"><v>1.234e+32</v></c>
    <c r="S1" t="str"><v>甲_x000D_乙 _x005F_x0020_</v></c></row>
    <row r="3"><c r="B3" t="inlineStr"><is><t>合并锚点</t></is></c><c r="C3"><v>12</v></c><c r="E3" s="4"><v>45123</v></c></row>
    <row r="4"><c r="B4" t="str"><v>不可见</v></c></row>
    <row r="1048576"><c r="XFD1048576" t="inlineStr"><is><t>稀疏末格</t></is></c></row>
    """#
}

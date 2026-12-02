import AppKit
import XCTest
@testable import Bailey

@MainActor
final class SourceLineProjectionTests: XCTestCase {
    func testHiddenLastLineWithoutTerminatorStillCountsAsAHiddenRow() {
        let storage = NSTextStorage(string: "header\n  tail")
        let content = SourceContentStorage()
        content.install(storage, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        content.hiddenRanges = [7..<storage.length]
        XCTAssertEqual(editor.totalVisibleSourceRows, 1)
        XCTAssertEqual(editor.sourceDisplayRow(forUTF16: storage.length - 1), 0)
        XCTAssertEqual(editor.sourceUTF16Offset(forDisplayRow: 0), 0)
    }

    func testHiddenNativeParagraphsShareSourceBytesAndMapBothDirections() throws {
        let original = "first\r\n  hidden α\r\n  hidden β\r\nlast\r\n"
        let storage = NSTextStorage(string: original)
        let content = SourceContentStorage()
        content.install(storage, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        let hidden = (original as NSString).range(of: "  hidden α\r\n  hidden β\r\n")
        content.hiddenRanges = [hidden.location..<NSMaxRange(hidden)]
        let last = (original as NSString).range(of: "last").location
        XCTAssertEqual(editor.totalVisibleSourceRows, 3)
        XCTAssertEqual(editor.sourceDisplayRow(forUTF16: last), 1)
        XCTAssertEqual(editor.sourceUTF16Offset(forDisplayRow: 1), last)
        XCTAssertEqual(editor.sourceUTF16Offset(forDisplayRow: 0), 0)
        XCTAssertEqual(editor.sourceDisplayRow(forUTF16: hidden.location), 0)
        var displayed: [Int] = []
        _ = content.enumerateTextElements(from: nil, options: []) {
            if let range = $0.elementRange {
                displayed.append(content.offset(from: content.documentRange.location, to: range.location))
            }
            return true
        }
        XCTAssertEqual(displayed, [0, last])
        XCTAssertEqual(Data(storage.string.utf8), Data(original.utf8))
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
        content.hiddenRanges = []
        XCTAssertEqual(editor.totalVisibleSourceRows, 5)
        XCTAssertEqual(editor.sourceDisplayRow(forUTF16: last), 3)
    }

    func testProjectionHandlesNestedUnionEndpointsAndLargeInverseQueries() {
        let projection = SourceLineProjection(sourceLineCount: 100_000, hidden: [1..<100, 200..<1_000])
        XCTAssertEqual(projection.visibleLineCount, 99_101)
        XCTAssertEqual(projection.displayRow(forSourceRow: 50), 0)
        XCTAssertEqual(projection.displayRow(forSourceRow: 100), 1)
        XCTAssertEqual(projection.displayRow(forSourceRow: 500), 100)
        XCTAssertEqual(projection.sourceRow(forDisplayRow: 101), 1_000)
        XCTAssertEqual(projection.sourceRow(forDisplayRow: 99_100), 99_999)
    }
}

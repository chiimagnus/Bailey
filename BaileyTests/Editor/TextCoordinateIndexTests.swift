import AppKit
import SwiftTreeSitter
import XCTest
@testable import Bailey

private extension NativeTextLineIndex {
    func point(at offset: Int) -> Point? {
        utf16Coordinate(at: offset).map { Point(row: $0.row, column: $0.byteColumn) }
    }
}

/// Independent LF oracle: one bulk UTF-16 copy and one pass over the actual bytes.
private func fullLFStarts(_ text: NSString) -> [Int] {
    let count = text.length
    var starts = [0]
    let units = [UInt16](unsafeUninitializedCapacity: count) { buffer, initialized in
        if count != 0 {
            text.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: count))
        }
        initialized = count
    }
    for offset in units.indices where units[offset] == 10 { starts.append(offset + 1) }
    return starts
}

@MainActor
class TextCoordinateIndexFixture: XCTestCase {
    fileprivate func check(_ index: NativeTextLineIndex, text: String, parser: Parser,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(index.length, text.utf16.count, file: file, line: line)
        var row = 0
        var column = 0
        XCTAssertEqual(index.point(at: 0), .zero, file: file, line: line)
        for (offset, unit) in text.utf16.enumerated() {
            if unit == 10 { row += 1; column = 0 } else { column += 2 }
            XCTAssertEqual(index.point(at: offset + 1), Point(row: row, column: column), file: file, line: line)
        }
        XCTAssertNil(index.point(at: -1), file: file, line: line)
        XCTAssertNil(index.point(at: text.utf16.count + 1), file: file, line: line)
        let root = try XCTUnwrap(parser.parse(text)?.rootNode, file: file, line: line)
        XCTAssertEqual(index.point(at: root.range.location), root.pointRange.lowerBound, file: file, line: line)
        XCTAssertEqual(index.point(at: NSMaxRange(root.range)), root.pointRange.upperBound, file: file, line: line)
    }
}

@MainActor
final class TextCoordinateIndexTests: TextCoordinateIndexFixture {
    func testLargeDocumentEditCosts() throws {
        for rows in [382, 1_000, 10_000, 100_000] {
            let source = String(repeating: "struct Item { let value = 123 } // 中文 👋\n", count: rows)
            var index = NativeTextLineIndex(gitLF: source)
            let buffer = NSMutableString(string: source)
            for position in [0, source.utf16.count / 2, source.utf16.count] {
                var durations: [Double] = []
                for _ in 0..<30 {
                    buffer.insert("a", at: position)
                    let started = CFAbsoluteTimeGetCurrent()
                    index.replace(in: NSRange(location: position, length: 0), replacementLength: 1, text: buffer)
                    let first = CFAbsoluteTimeGetCurrent() - started
                    buffer.deleteCharacters(in: NSRange(location: position, length: 1))
                    let second = CFAbsoluteTimeGetCurrent()
                    index.replace(in: NSRange(location: position, length: 1), replacementLength: 0, text: buffer)
                    durations.append((first + CFAbsoluteTimeGetCurrent() - second) * 1_000)
                }
                durations.sort()
                print("EDITOR_INDEX rows=\(rows) offset=\(position) pair_ms median=\(durations[15]) p95=\(durations[28]) max=\(durations[29])")
                XCTAssertEqual(index.length, source.utf16.count)
                XCTAssertEqual(index.point(at: source.utf16.count)?.row, UInt32(rows))
            }
        }
    }

    func testNativeLineIndexEditCosts() {
        let source = NSMutableString(string: String(repeating: "item line\n", count: 100_000))
        var index = NativeTextLineIndex(source)
        for position in [0, source.length / 2, source.length] {
            var durations: [Double] = []
            for _ in 0..<30 {
                let started = CFAbsoluteTimeGetCurrent()
                source.insert("a", at: position)
                index.replace(in: NSRange(location: position, length: 0),
                              replacementLength: 1, text: source)
                source.deleteCharacters(in: NSRange(location: position, length: 1))
                index.replace(in: NSRange(location: position, length: 1),
                              replacementLength: 0, text: source)
                durations.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
            }
            durations.sort()
            print("EDITOR_NATIVE_INDEX rows=100000 offset=\(position) pair_ms median=\(durations[15]) p95=\(durations[28]) max=\(durations[29])")
            XCTAssertEqual(index.length, source.length)
            XCTAssertEqual(index.row(at: source.length), 100_000)
        }
    }

    func testSwiftGitLFIndexMatchesFoundationForLargeMixedUTF16Sources() {
        let sources = [
            "",
            "a\r\nb\n👋\u{2028}c\u{2029}\n",
            String(repeating: "x👋\r\ny\u{2028}z\n", count: 50_000) + "tail",
        ]
        for source in sources {
            let started = CFAbsoluteTimeGetCurrent()
            var swift = NativeTextLineIndex(gitLF: source)
            let swiftMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
            let foundationStarted = CFAbsoluteTimeGetCurrent()
            let foundation = NativeTextLineIndex(source as NSString, breakMode: .gitLF)
            let foundationMs = (CFAbsoluteTimeGetCurrent() - foundationStarted) * 1_000
            print("AUDIT_GIT_LF_INDEX utf16=\(source.utf16.count) swiftMs=\(swiftMs) foundationMs=\(foundationMs)")
            XCTAssertEqual(swift.length, foundation.length)
            XCTAssertEqual(swift.lineCount, foundation.lineCount)
            for row in 0..<swift.lineCount {
                XCTAssertEqual(swift.offset(atLine: row), foundation.offset(atLine: row))
            }
            for offset in [0, 1, source.utf16.count / 4, source.utf16.count / 2,
                           source.utf16.count - 1, source.utf16.count] where offset >= 0 {
                XCTAssertEqual(swift.row(at: offset), foundation.row(at: offset))
            }
            let oldEnd = (source as NSString).length
            let insertion = "\n👋\r\n"
            let updated = source + insertion
            swift.replace(in: NSRange(location: oldEnd, length: 0),
                          replacementLength: insertion.utf16.count, text: updated as NSString)
            let fresh = NativeTextLineIndex(gitLF: updated)
            XCTAssertEqual(swift.lineCount, fresh.lineCount)
            XCTAssertEqual(swift.length, fresh.length)
            for row in 0..<swift.lineCount {
                XCTAssertEqual(swift.offset(atLine: row), fresh.offset(atLine: row))
            }
        }
    }

    func testHundredThousandLineStructuralNewlineEditCostsAndCoordinates() {
        let original = String(repeating: "item\n", count: 100_000)
        for position in [0, original.utf16.count / 2, original.utf16.count] {
            let source = NSMutableString(string: original)
            var native = NativeTextLineIndex(source)
            var coordinates = NativeTextLineIndex(gitLF: original)
            for insertion in ["\n", "\r\n", "\u{2028}", "\u{2029}"] {
                let count = insertion.utf16.count
                var nativeDurations: [Double] = []
                var coordinateDurations: [Double] = []
                for iteration in 0..<12 {
                    source.insert(insertion, at: position)
                    var started = CFAbsoluteTimeGetCurrent()
                    native.replace(in: NSRange(location: position, length: 0),
                                   replacementLength: count, text: source)
                    nativeDurations.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                    started = CFAbsoluteTimeGetCurrent()
                    coordinates.replace(in: NSRange(location: position, length: 0), replacementLength: count, text: source)
                    coordinateDurations.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                    if iteration == 0 {
                        let freshNative = NativeTextLineIndex(source)
                        let freshCoordinates = NativeTextLineIndex(gitLF: source as String)
                        XCTAssertEqual(native.lineCount, freshNative.lineCount)
                        for offset in [0, position, position + count, source.length] {
                            XCTAssertEqual(native.row(at: offset), freshNative.row(at: offset))
                            XCTAssertEqual(coordinates.point(at: offset), freshCoordinates.point(at: offset))
                        }
                    }

                    source.deleteCharacters(in: NSRange(location: position, length: count))
                    started = CFAbsoluteTimeGetCurrent()
                    native.replace(in: NSRange(location: position, length: count),
                                   replacementLength: 0, text: source)
                    nativeDurations.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                    started = CFAbsoluteTimeGetCurrent()
                    coordinates.replace(in: NSRange(location: position, length: count), replacementLength: 0, text: source)
                    coordinateDurations.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                    XCTAssertEqual(native.length, source.length)
                    XCTAssertEqual(coordinates.length, source.length)
                }
                nativeDurations.sort()
                coordinateDurations.sort()
                print("EDITOR_STRUCTURAL_INDEX utf16=\(count) offset=\(position) native_ms=\(nativeDurations[12]) coordinate_ms=\(coordinateDurations[12])")
                let fresh = NativeTextLineIndex(source)
                XCTAssertEqual(native.lineCount, fresh.lineCount)
                for row in [0, 1, native.lineCount / 4, native.lineCount / 2, native.lineCount - 1] {
                    XCTAssertEqual(native.offset(atLine: row), fresh.offset(atLine: row))
                }
                XCTAssertEqual(coordinates.point(at: position),
                               Point(row: position / 5, column: 0))
            }
        }
    }
}

@MainActor
final class TextCoordinateCorrectnessTests: TextCoordinateIndexFixture {
    func testFullLFOraclePreservesAllUTF16Boundaries() {
        for text in ["", "\n", "\r", "\r\n", "a\r\nb\u{0085}c\u{2028}d\u{2029}\n",
                     "中文👋e\u{301}\n\n", "👩🏽‍💻\n尾", String(repeating: "x👋\r\n", count: 100_000)] {
            let expected = [0] + text.utf16.enumerated().compactMap { $0.element == 10 ? $0.offset + 1 : nil }
            XCTAssertEqual(fullLFStarts(text as NSString), expected)
        }
    }

    func testPreparedParserCoordinatesAreExactAndCancellable() throws {
        let text = "中文👩🏽‍💻\r\na\rb\u{2028}e\u{301}\u{2029}\n"
            + String(repeating: "x\r\n", count: 10_000)
        let longParagraph = NSTextStorage(string: String(repeating: "中文👩🏽‍💻", count: 5_000))
        XCTAssertFalse(longParagraph.string.isContiguousUTF8)
        for source in [text, longParagraph.string] {
            var checkpoints = 0
            XCTAssertNil(NativeTextLineIndex.prepareGitLF(source, isCancelled: {
                checkpoints += 1
                return checkpoints == 3
            }))
            XCTAssertEqual(checkpoints, 3, "Cancellation must not publish a partial index, even without LF")
        }
        let prepared = try XCTUnwrap(NativeTextLineIndex.prepareGitLF(text))
        var index = prepared
        var row = 0, column = 0
        for (offset, unit) in text.utf16.enumerated() {
            XCTAssertEqual(index.point(at: offset), Point(row: row, column: column))
            if unit == 10 { row += 1; column = 0 } else { column += 2 }
        }
        XCTAssertEqual(index.length, text.utf16.count)
        XCTAssertEqual(index.point(at: index.length), Point(row: row, column: column))
        XCTAssertNil(index.point(at: index.length + 1))
        index.replace(in: NSRange(location: 0, length: 0), replacementLength: 2, text: ("Z\n" + text) as NSString)
        XCTAssertEqual(index.point(at: 2), Point(row: 1, column: 0))
        XCTAssertEqual(prepared.length, text.utf16.count, "Native edits belong to the handed-off index")
    }

    func testNativeLineScanPreservesFoundationBoundariesAcrossUTF16Pages() {
        for start in [15, 16, 255, 256, 4_094, 4_095, 4_096, 4_097, 8_191, 8_192] {
            for ending in ["", "\r", "\n", "\r\n", "\u{0085}", "\u{2028}", "\u{2029}"] {
                let source = (String(repeating: "x", count: start)
                    + "\r\n👩🏽‍💻\u{0085}a\u{2028}b\u{2029}中\u{000C}\u{000B}c\r" + ending) as NSString
                var expected = [0]
                var offset = 0
                while offset < source.length {
                    var end = 0, body = 0
                    source.getLineStart(nil, end: &end, contentsEnd: &body,
                                        for: NSRange(location: offset, length: 0))
                    if end < source.length || body < end { expected.append(end) }
                    offset = end
                }
                let index = NativeTextLineIndex(source)
                XCTAssertEqual((0..<index.lineCount).map { index.offset(atLine: $0) }, expected)
                XCTAssertEqual(index.offset(atLine: index.lineCount), source.length)
            }
        }
    }

    func testRelativeLineBlockWidensWithoutChangingOtherCoordinates() {
        let text = NSMutableString(string: String(repeating: "a", count: 32_573) + "\r"
                                  + String(repeating: "x\n", count: 95)
                                  + String(repeating: "👋\r\n", count: 120))
        var native = NativeTextLineIndex(text)
        var git = NativeTextLineIndex(text, breakMode: .gitLF)
        XCTAssertEqual(native.offset(atLine: 96), 32_764)
        func replace(_ range: NSRange, with written: String) {
            text.replaceCharacters(in: range, with: written)
            native.replace(in: range, replacementLength: written.utf16.count, text: text)
            git.replace(in: range, replacementLength: written.utf16.count, text: text)
            let fresh = NativeTextLineIndex(text)
            XCTAssertEqual((0...native.lineCount).map { native.offset(atLine: $0) },
                           (0...fresh.lineCount).map { fresh.offset(atLine: $0) })
            XCTAssertEqual(native.nativeOnlyLineEndOffsets(), fresh.nativeOnlyLineEndOffsets())
            XCTAssertEqual((0..<git.lineCount).map { git.offset(atLine: $0) }, fullLFStarts(text))
        }
        replace(NSRange(location: 10, length: 0), with: "ABC")
        XCTAssertEqual(native.offset(atLine: 96), 32_767)
        replace(NSRange(location: 10, length: 0), with: "D")
        XCTAssertEqual(native.offset(atLine: 96), 32_768)
        replace(NSRange(location: 10, length: 4), with: "\r\n\r")
        replace(NSRange(location: 10, length: 3), with: "")
        XCTAssertEqual(native.offset(atLine: 96), 32_764)

        let maxCompact = NativeTextLineIndex((String(repeating: "a", count: 32_766) + "\r") as NSString)
        XCTAssertEqual(maxCompact.offset(atLine: 1), 32_767)
        XCTAssertEqual(maxCompact.nativeOnlyLineEndOffsets(), [32_767, 32_767])
    }

    func testNativeLineIndexHandlesBoundaryJoinsAndRandomEdits() throws {
        var trailing = NativeTextLineIndex("a\nb\nc\n")
        trailing.replace(in: NSRange(location: 2, length: 1), replacementLength: 1, text: "a\nx\nc\n")
        XCTAssertEqual((0..<trailing.lineCount).map { trailing.offset(atLine: $0) }, [0, 2, 4, 6])
        func expectedStarts(_ text: String) -> [Int] {
            let units = Array(text.utf16)
            var starts = [0]
            var offset = 0
            while offset < units.count {
                let unit = units[offset]
                offset += 1
                if unit == 13, offset < units.count, units[offset] == 10 { offset += 1 }
                if [10, 13, 0x85, 0x2028, 0x2029].contains(unit) { starts.append(offset) }
            }
            return starts
        }
        func expectedNativeOnly(_ text: String) -> Bool {
            let units = Array(text.utf16)
            for (offset, unit) in units.enumerated() {
                if unit == 13 && (offset + 1 == units.count || units[offset + 1] != 10) {
                    return true
                }
                if [0x85, 0x2028, 0x2029].contains(unit) { return true }
            }
            return false
        }
        var seed: UInt64 = 0xABCDEF1234
        func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(limit))
        }
        for original in ["", "\r\n", "a\r\nb\r", "中文👋\u{2028}e\u{301}\u{2029}\n", "a\u{0085}b", String(repeating: "x\r\n", count: 1_000)] {
            var text = original
            var index = NativeTextLineIndex(text as NSString)
            for _ in 0..<300 {
                let starts = expectedStarts(text)
                XCTAssertEqual((0..<index.lineCount).map { index.offset(atLine: $0) }, starts)
                XCTAssertEqual(index.hasNativeOnlySeparators, expectedNativeOnly(text))
                var boundaries = [0]
                for scalar in text.unicodeScalars { boundaries.append(boundaries.last! + scalar.utf16.count) }
                let first = next(boundaries.count)
                let last = first + next(boundaries.count - first)
                let range = NSRange(location: boundaries[first], length: boundaries[last] - boundaries[first])
                let replacement = ["", "\r", "\n", "\r\n", "👋", "\u{0085}", "\u{2028}", "\u{2029}", "abc"][next(9)]
                text = (text as NSString).replacingCharacters(in: range, with: replacement)
                let previousRows = index.lineCount
                let changed = index.replace(
                    in: range, replacementLength: replacement.utf16.count, text: text as NSString
                )
                XCTAssertEqual(changed.replaced.lowerBound, changed.inserted.lowerBound)
                XCTAssertEqual(index.lineCount,
                               previousRows - changed.replaced.count + changed.inserted.count)
                XCTAssertEqual(index.length, text.utf16.count)
                for (row, start) in expectedStarts(text).enumerated() { XCTAssertEqual(index.row(at: start), row) }
            }
            XCTAssertEqual((0..<index.lineCount).map { index.offset(atLine: $0) }, expectedStarts(text))
            XCTAssertEqual(index.hasNativeOnlySeparators, expectedNativeOnly(text))
        }
    }

    func testGitLFNativeLineIndexTracksMixedSeparatorsAndUnicodeEdits() throws {
        var seed: UInt64 = 0xC1A0F01D
        func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(limit))
        }
        let replacements = ["", "\r", "\n", "\r\n", "👋", "\u{2028}",
                            "\u{2029}", "abc", "x\n\n", "中文\n👋"]
        for original in ["", "\r\n", "a\rb\n", "中文👋\u{2028}e\u{301}\u{2029}\n",
                         String(repeating: "x\r\n", count: 1_000)] {
            var text = original
            var index = NativeTextLineIndex(text as NSString, breakMode: .gitLF)
            var expectedStarts = fullLFStarts(text as NSString)
            for _ in 0..<300 {
                XCTAssertEqual((0..<index.lineCount).map(index.offset(atLine:)), expectedStarts)
                var boundaries = [0]
                for scalar in text.unicodeScalars {
                    boundaries.append(boundaries[boundaries.count - 1] + scalar.utf16.count)
                }
                let first = next(boundaries.count)
                let last = first + next(boundaries.count - first)
                let range = NSRange(location: boundaries[first],
                                    length: boundaries[last] - boundaries[first])
                let replacement = replacements[next(replacements.count)]
                text = (text as NSString).replacingCharacters(in: range, with: replacement)
                index.replace(in: range, replacementLength: replacement.utf16.count,
                              text: text as NSString)
                expectedStarts = fullLFStarts(text as NSString)
                XCTAssertEqual(index.length, text.utf16.count)
                XCTAssertEqual((0..<index.lineCount).map(index.offset(atLine:)), expectedStarts)
                for (row, offset) in expectedStarts.enumerated() {
                    XCTAssertEqual(index.row(at: offset), row)
                }
            }
        }
    }

    func testSequentialNativeLineRangesExactlyMatchIndexedOffsets() throws {
        let sources = [
            "",
            "a\r\nb\nc\r中文👋\u{2028}next\u{2029}\n",
            String(repeating: "line中文👋\r\nnext\u{2028}\n", count: 50_000)
                + "最后一行\r"
        ]
        for source in sources {
            for mode in [NativeTextLineIndex.BreakMode.native, .gitLF] {
                var index = NativeTextLineIndex(source as NSString, breakMode: mode)
                var row = 0
                var previous = 0
                index.forEachLineRange { start, end in
                    XCTAssertEqual(start, previous)
                    XCTAssertEqual(start, index.offset(atLine: row))
                    XCTAssertTrue(end >= start && end <= index.length)
                    previous = end
                    row += 1
                    return true
                }
                XCTAssertEqual(row, index.lineCount)
                XCTAssertEqual(previous, index.length)
                let requested = index.lineCount / 2
                var visited = 0
                index.forEachLineRange(in: requested..<index.lineCount) { start, end in
                    XCTAssertEqual(start, index.offset(atLine: requested))
                    XCTAssertEqual(end, index.offset(atLine: requested + 1))
                    visited += 1
                    return false
                }
                XCTAssertEqual(visited, 1, "Do not walk remaining lines after the callback stops")

                let prefix = "汉字\r\n"
                let updated = prefix + source
                index.replace(in: NSRange(location: 0, length: 0),
                              replacementLength: prefix.utf16.count, text: updated as NSString)
                var starts: [Int] = []
                index.forEachLineRange { start, _ in starts.append(start); return true }
                XCTAssertEqual(starts, (0..<index.lineCount).map(index.offset(atLine:)))
                XCTAssertEqual(index.length, updated.utf16.count)
                index.replace(in: NSRange(location: 0, length: prefix.utf16.count),
                              replacementLength: 0, text: source as NSString)
                starts.removeAll()
                index.forEachLineRange { start, _ in starts.append(start); return true }
                XCTAssertEqual(starts, (0..<index.lineCount).map(index.offset(atLine:)))
                XCTAssertEqual(index.length, source.utf16.count)
            }
        }
    }

    func testCrossBlockPasteAndDeleteKeepNativeAndBorrowedLFCoordinatesIndependent() throws {
        let original = String(repeating: "开头👋\r\n", count: 620)
        let storage = NSMutableString(string: original)
        var native = NativeTextLineIndex(storage)
        var lf = try XCTUnwrap(native.sharingGitLF())
        let frozen = native
        for (first, count, replacement) in [
            (73, 0, String(repeating: "a\u{85}b\u{2028}c\u{2029}尾\r\n", count: 190)),
            (27, 593, "中间👋\r\n"),
            (1, 59, String(repeating: "restore\n", count: 149)),
            (0, 110, ""),
        ] {
            let start = native.offset(atLine: first)
            let end = native.offset(atLine: first + count)
            let range = NSRange(location: start, length: end - start)
            storage.replaceCharacters(in: range, with: replacement)
            native.replace(in: range, replacementLength: replacement.utf16.count, text: storage)
            lf.replace(in: range, replacementLength: replacement.utf16.count, text: storage)

            var expected = [0], location = 0
            while location < storage.length {
                var end = 0, body = 0
                storage.getLineStart(nil, end: &end, contentsEnd: &body,
                                     for: NSRange(location: location, length: 0))
                if end > body { expected.append(end) }
                location = end
            }
            XCTAssertEqual((0..<native.lineCount).map(native.offset(atLine:)), expected)
            XCTAssertEqual((0..<lf.lineCount).map(lf.offset(atLine:)), fullLFStarts(storage))
            XCTAssertEqual(native.row(at: storage.length), expected.count - 1)
            XCTAssertEqual(frozen.offset(atLine: 533), 533 * "开头👋\r\n".utf16.count)
            XCTAssertEqual(frozen.lineCount, 621)
        }
    }

    func testNativeHundredThousandLineEditsMatchFreshIndex() throws {
        let source = NSMutableString(string: String(repeating: "a\r\nb\u{2028}c\u{2029}d\n", count: 25_000))
        var index = NativeTextLineIndex(source)
        let replacements = ["", "👋", "\r", "\n", "\r\n", "a\u{2028}b", "\u{2029}", "\n\n"]
        for iteration in 0..<24 {
            let row = [0, index.lineCount / 4, index.lineCount / 2, index.lineCount - 1][iteration % 4]
            let location = index.offset(atLine: row)
            let end = iteration.isMultiple(of: 3) && row + 1 < index.lineCount
                ? index.offset(atLine: row + 1) : location
            let range = NSRange(location: location, length: end - location)
            let replacement = replacements[iteration % replacements.count]
            source.replaceCharacters(in: range, with: replacement)
            index.replace(in: range, replacementLength: replacement.utf16.count, text: source)
            let fresh = NativeTextLineIndex(source)
            XCTAssertEqual(index.length, source.length)
            XCTAssertEqual(index.hasNativeOnlySeparators, fresh.hasNativeOnlySeparators,
                           "iteration=\(iteration)")
            XCTAssertEqual((0..<index.lineCount).map { index.offset(atLine: $0) },
                           (0..<fresh.lineCount).map { fresh.offset(atLine: $0) },
                           "iteration=\(iteration)")
            for offset in [0, 1, source.length / 4, source.length / 2,
                           3 * source.length / 4, source.length - 1, source.length] {
                XCTAssertEqual(index.row(at: offset), fresh.row(at: offset), "iteration=\(iteration)")
            }
        }
    }

    func testHundredThousandLinesEraseToEmptyAndRestore() {
        let original = String(repeating: "a\r\nb\u{2028}c\u{2029}d\n", count: 25_000)
        let source = NSMutableString(string: original)
        var native = NativeTextLineIndex(source)
        var coordinates = NativeTextLineIndex(gitLF: original)
        let length = source.length
        source.setString("")
        native.replace(in: NSRange(location: 0, length: length), replacementLength: 0, text: source)
        coordinates.replace(in: NSRange(location: 0, length: length), replacementLength: 0, text: source)
        XCTAssertEqual(native.lineCount, 1)
        XCTAssertEqual(native.offset(atLine: 0), 0)
        XCTAssertEqual(native.length, 0)
        XCTAssertEqual(coordinates.point(at: 0), .zero)
        XCTAssertNil(coordinates.point(at: 1))

        source.setString(original)
        native.replace(in: NSRange(location: 0, length: 0), replacementLength: length, text: source)
        coordinates.replace(in: NSRange(location: 0, length: 0), replacementLength: length, text: source)
        let fresh = NativeTextLineIndex(source)
        XCTAssertEqual(native.lineCount, fresh.lineCount)
        for row in [0, native.lineCount / 4, native.lineCount / 2, native.lineCount - 1] {
            XCTAssertEqual(native.offset(atLine: row), fresh.offset(atLine: row))
        }
        let freshCoordinates = NativeTextLineIndex(gitLF: original)
        for offset in [0, length / 4, length / 2, length] {
            XCTAssertEqual(coordinates.point(at: offset), freshCoordinates.point(at: offset))
        }
    }

    func testHundredThousandLineOffsetEditsMatchFullScan() throws {
        let initial = String(repeating: "item\n", count: 100_000)
        let text = NSMutableString(string: initial)
        var index = NativeTextLineIndex(gitLF: initial)
        var starts = fullLFStarts(text)
        for iteration in 0..<24 {
            let row = [0, starts.count / 2, starts.count - 1, starts.count / 4][iteration % 4]
            let start = starts[row]
            let range = iteration.isMultiple(of: 3)
                ? NSRange(location: start, length: row + 1 < starts.count ? starts[row + 1] - start : 0)
                : NSRange(location: start, length: 0)
            let replacement = ["👋", "\n", "\r\n中文\n", "", "a\nb", "e\u{301}", "x"][iteration % 7]
            text.replaceCharacters(in: range, with: replacement)
            index.replace(in: range, replacementLength: replacement.utf16.count, text: text)
            starts = fullLFStarts(text)
            let size = text.length
            XCTAssertEqual(index.length, size)
            let checkpoints = [0, 1, size / 4, size / 2, 3 * size / 4, size - 1, size,
                               start, min(start + replacement.utf16.count, size)]
            // Query the same checkpoints in ascending order in a single sweep.
            var position = 0
            for offset in checkpoints.sorted() where offset >= 0 && offset <= size {
                while position + 1 < starts.count && starts[position + 1] <= offset { position += 1 }
                XCTAssertEqual(index.point(at: offset),
                               Point(row: position, column: (offset - starts[position]) * 2),
                               "iteration=\(iteration) offset=\(offset)")
            }
            XCTAssertNil(index.point(at: size + 1))
        }
    }

    func testLFByteColumnsAndReplacementBoundariesMatchParser() throws {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(language.parser)
        for original in ["", "\n", "a\r\nb\r", "// 中文👋\u{2028}\u{2029}\nlet café = 1\n"] {
            var index = NativeTextLineIndex(gitLF: original)
            try check(index, text: original, parser: parser)
            var text = original
            for replacement in ["\n\n", "\r\n👋", "same", "", "\n"] {
                let range = NSRange(location: 0, length: text.utf16.count)
                text = replacement
                index.replace(in: range, replacementLength: replacement.utf16.count, text: text as NSString)
                try check(index, text: text, parser: parser)
            }
        }
    }

    func testSeededEditsMatchDirectScanAndFreshParser() throws {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let parser = Parser()
        try parser.setLanguage(language.parser)
        var text = "// 中文 👋\r\nlet café = 1\n"
        var index = NativeTextLineIndex(gitLF: text)
        var seed: UInt64 = 0xC001D00D
        func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(limit))
        }
        let replacements = ["", "A", "\n", "\r", "\r\n", "中文", "👋", "e\u{301}", "\u{2028}", "\u{2029}"]
        for _ in 0..<400 {
            var boundaries = [0]
            for scalar in text.unicodeScalars {
                boundaries.append(boundaries.last! + scalar.utf16.count)
            }
            let first = next(boundaries.count)
            let last = first + next(boundaries.count - first)
            let range = NSRange(location: boundaries[first], length: boundaries[last] - boundaries[first])
            let replacement = replacements[next(replacements.count)]
            text = (text as NSString).replacingCharacters(in: range, with: replacement)
            index.replace(in: range, replacementLength: replacement.utf16.count, text: text as NSString)
            try check(index, text: text, parser: parser)
        }
    }
}

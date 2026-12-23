import AppKit
import Foundation
import XCTest
@testable import Bailey

class DiffEngineFixture: XCTestCase {
    fileprivate func assertVerifiedHunksAgreeWithOriginalDiff(
        _ content: GitWorktreeComparison.Content,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let reused = try XCTUnwrap(content.verifiedCore(), file: file, line: line)
        let original = DiffCore.compute(oldText: content.old, newText: content.new)
        XCTAssertEqual(reused.ops, original.ops, file: file, line: line)
        for (borrowed, fresh) in [(reused.oldLines, original.oldLines), (reused.newLines, original.newLines)] {
            XCTAssertEqual(borrowed.map(\.utf16Range), fresh.map(\.utf16Range), file: file, line: line)
            XCTAssertTrue(zip(borrowed, fresh).allSatisfy { first, second in first.text.utf8.elementsEqual(second.text.utf8) },
                          "Verified rows must address the exact displayed string", file: file, line: line)
        }
        XCTAssertEqual(reused.oldMissingNewline, original.oldMissingNewline, file: file, line: line)
        XCTAssertEqual(reused.newMissingNewline, original.newMissingNewline, file: file, line: line)
    }
}

final class DiffEngineTests: DiffEngineFixture {
    func testExactDecodedComparisonPreservesForeignUnicodeAndSurrogateRepair() {
        let sample = String(repeating: "café 👩🏽‍💻\u{2028}\u{0000}\r\n", count: 257)
        let first = NSTextStorage(string: sample)
        let second = NSTextStorage(string: sample)
        let decomposed = NSTextStorage(string: sample.replacingOccurrences(of: "é", with: "e\u{301}"))
        let foreign = first.string
        XCTAssertNil(foreign.utf8.withContiguousStorageIfAvailable { _ in true },
                     "The fixture must exercise Cocoa's non-contiguous encoding")
        XCTAssertTrue(DiffEngine.haveSameUTF8(foreign, second.string))
        XCTAssertTrue(DiffEngine.haveSameUTF8(foreign[...], sample[...]))
        XCTAssertFalse(DiffEngine.haveSameUTF8(foreign, decomposed.string))
        XCTAssertFalse(DiffEngine.haveSameUTF8(foreign[...], decomposed.string[...]))

        // Cocoa can preserve an unpaired surrogate after editing one half of
        // a pair. Swift's encoding views both decode it to U+FFFD.
        let raw = NSMutableString(string: "line 😀 end")
        raw.deleteCharacters(in: NSRange(location: 5, length: 1))
        let copied = raw.copy() as! NSString
        XCTAssertEqual(copied.character(at: 5), 0xDE00)
        let repaired = copied as String
        let replacement = "line \u{FFFD} end"
        XCTAssertTrue(repaired.utf8.elementsEqual(replacement.utf8))
        XCTAssertTrue(DiffEngine.haveSameUTF8(repaired, replacement))
        XCTAssertFalse(DiffEngine.haveSameUTF8(repaired, "line X end"))
    }

    func testReviewRendersBorrowedSourceRunsWithExactBytesAndOffsets() throws {
        let common = (1...45).map { "同一行 \($0) 🎼\r\n" }
        let before = common[..<22].joined() + "老🐈\u{2028}e\u{301}\r\n\r\n"
        let after = common[22...].joined()
        let pairs = [
            ("", ""), ("", "新增🎹\r\n\n尾巴"), ("删除\r\n行\r", ""),
            ("same\r\nlast\r\n", "same\r\nlast\r"),
            ("café\r\n尾\u{2028}行", "cafe\u{301}\r\n尾\u{2028}行"),
            (before + "older\r\n" + after, before + "new\n变化\r\n" + after),
            (common.joined(), common.joined()),
        ]

        for (old, new) in pairs {
            for materialized in [true, false] {
                let oldStore = NSTextStorage(string: old)
                let newStore = NSTextStorage(string: new)
                let core = DiffCore.compute(oldText: materialized ? old : oldStore.string,
                                            newText: materialized ? new : newStore.string)
                let rawBefore = old as NSString
                let rawAfter = new as NSString
                func check(_ projection: DiffSideDocument) {
                    var expected = ""
                    var cursor = 0
                    XCTAssertEqual(projection.lineStartOffsets.count, projection.rows.count)
                    for (index, row) in projection.rows.enumerated() {
                        let slice: String
                        switch row.source {
                        case .old: slice = rawBefore.substring(with: row.sourceRange)
                        case .new: slice = rawAfter.substring(with: row.sourceRange)
                        case .none:
                            XCTAssertTrue(row.kind == .collapsed || row.kind == .filler)
                            slice = ""
                        }
                        XCTAssertEqual(projection.lineStartOffsets[index], cursor)
                        XCTAssertEqual(DiffSideDocument.rowIndex(in: projection.lineStartOffsets, at: cursor), index)
                        expected += slice + "\n"
                        cursor += slice.utf16.count + 1
                    }
                    XCTAssertTrue(projection.text.utf8.elementsEqual(expected.utf8),
                                  "Projection must preserve exact CR/LF and canonically distinct Unicode bytes")
                }
                let layouts: [[Range<Int>]?] = [nil, [], [4..<11, 25..<36]]
                for revealed in layouts {
                    let result = DiffComputation.review(core: core, revealedLines: revealed)
                    check(result.unified)
                    check(result.splitLeft)
                    check(result.splitRight)
                    check(DiffComputation.unifiedReview(core: core, revealedLines: revealed))
                    let editing = DiffComputation.editing(core: core, revealedLines: revealed, split: true)
                    check(try XCTUnwrap(editing.split).left)
                }
                if old.utf8.elementsEqual(new.utf8) {
                    let unfolded = DiffComputation.review(core: core, revealedLines: nil)
                    XCTAssertTrue(unfolded.splitLeft.text.utf8.elementsEqual(old.utf8))
                    XCTAssertTrue(unfolded.splitRight.text.utf8.elementsEqual(new.utf8))
                }
            }
        }
    }

    func testSmallSyntaxReplacementUsesExactRawGitLineBoundaries() throws {
        let body = String(repeating: "let value = 13 // 中文\r\n", count: 15_000)
        let startRow = 15_000
        for (before, after, suffix) in [
            ("let token = \"😀\"\r\n", "let token = \"计数 🧬\"\r\n", "let last = 1\r"),
            ("", "let token = \"\u{65}\u{301}\"\r\n", "let last = 1"),
            ("let last = \"😀\"\r", "let last = \"🧬\"", "")
        ] {
            let old = body + before + suffix
            let new = body + after + suffix
            let core = DiffCore.compute(oldText: old, newText: new)
            let edit = try XCTUnwrap(core.smallSourceReplacement(original: old, modified: new))
            let change = NSRange(location: edit.start.offset, length: edit.oldEnd.offset - edit.start.offset)
            let incoming = NSRange(location: edit.start.offset, length: edit.newEnd.offset - edit.start.offset)
            let snapshot = old as NSString, replacement = new as NSString
            let reconstructed = snapshot.replacingCharacters(in: change, with: replacement.substring(with: incoming))
            XCTAssertTrue(DiffEngine.haveSameUTF8(reconstructed, new))
            XCTAssertEqual(edit.start.row, startRow)
            XCTAssertEqual(edit.start.column, 0)
            XCTAssertEqual(edit.oldEnd.row, startRow + (before.last == "\r\n" ? 1 : 0))
            XCTAssertEqual(edit.newEnd.row, startRow + (after.last == "\r\n" ? 1 : 0))
            XCTAssertNil(core.smallSourceReplacement(original: "x" + old, modified: new))
        }

        let large = String(repeating: "-", count: 8_193)
        let old = body + large + "\n"
        let new = body + "new\n"
        XCTAssertNil(DiffCore.compute(oldText: old, newText: new).smallSourceReplacement(original: old, modified: new))

        // Shape-valid operations are not a content proof for a parser.
        let oldRaw = body + "change = 1\n" + "let tail = 0\n"
        let newRaw = body + "change = 2\n" + "let tail = 3\n"
        let shapeOnly = try XCTUnwrap(DiffCore.fromVerifiedOperations(oldText: oldRaw, newText: newRaw, operations: [
            .equal(oldStart: 0, newStart: 0, count: startRow),
            .delete(oldStart: startRow, count: 1), .insert(newStart: startRow, count: 1),
            .equal(oldStart: startRow + 1, newStart: startRow + 1, count: 1)
        ]))
        XCTAssertNil(shapeOnly.smallSourceReplacement(original: oldRaw, modified: newRaw))
    }

    func testIntralineTokenLimitPreservesUnicodeRangesAndLongGroupedWords() throws {
        let prefix = String(repeating: ".", count: 399)
        let old = prefix + "🧑‍💻"
        let new = prefix + "音"
        let accepted = try XCTUnwrap(DiffIntraline.diff(old: old[...], new: new[...]))
        XCTAssertEqual(accepted.oldRanges, [NSRange(location: 399, length: 5)])
        XCTAssertEqual(accepted.newRanges, [NSRange(location: 399, length: 1)])
        XCTAssertNil(DiffIntraline.diff(old: (old + "!")[...], new: new[...]))
        XCTAssertNil(DiffIntraline.diff(old: old[...], new: (new + "?")[...]))
        XCTAssertNil(DiffIntraline.diff(old: old[...], new: old[...]))

        let combinedA = prefix + "a\u{0301}"
        let combinedE = prefix + "e\u{0301}"
        let composed = try XCTUnwrap(DiffIntraline.diff(old: combinedA[...], new: combinedE[...]))
        XCTAssertEqual(composed.oldRanges, [NSRange(location: 399, length: 2)])
        XCTAssertEqual(composed.newRanges, [NSRange(location: 399, length: 2)])

        // A long run of letters is one token, not one token per UTF-16 unit.
        let grouped = String(repeating: "界", count: 32_768) + " "
        let long = try XCTUnwrap(DiffIntraline.diff(old: (grouped + "🧑‍💻")[...], new: (grouped + "的")[...]))
        XCTAssertEqual(long.oldRanges, [NSRange(location: 32_769, length: 5)])
        XCTAssertEqual(long.newRanges, [NSRange(location: 32_769, length: 1)])
    }

    func testSharedTokenIntralineBoundaryKeepsExactEmphasis() throws {
        for tokenCount in [399, 400, 401] {
            let changedCount = tokenCount / 2
            let commonCount = tokenCount - changedCount
            let beforeLine = String(repeating: "+", count: changedCount)
                + String(repeating: "=", count: commonCount) + "\n"
            let afterLine = String(repeating: "-", count: changedCount)
                + String(repeating: "=", count: commonCount) + "\n"
            for lineCount in [1, 10, 100] {
                let before = String(repeating: beforeLine, count: lineCount)
                let after = String(repeating: afterLine, count: lineCount)
                let core = try XCTUnwrap(DiffCore.fromVerifiedOperations(
                    oldText: before, newText: after,
                    operations: [.delete(oldStart: 0, count: lineCount),
                                 .insert(newStart: 0, count: lineCount)]))
                let started = CFAbsoluteTimeGetCurrent()
                let projection = DiffComputation.review(core: core, revealedLines: [])
                let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
                let removed = projection.unified.rows.filter { $0.kind == .removed }
                let added = projection.unified.rows.filter { $0.kind == .added }
                XCTAssertEqual(removed.count, lineCount)
                XCTAssertEqual(added.count, lineCount)
                XCTAssertEqual(projection.splitLeft.rows.count, lineCount)
                XCTAssertEqual(projection.splitRight.rows.count, lineCount)
                let expected = tokenCount > 400 ? [] : [NSRange(location: 0, length: changedCount)]
                for row in removed { XCTAssertEqual(row.emphasis, expected) }
                for row in added { XCTAssertEqual(row.emphasis, expected) }
                for row in projection.splitLeft.rows { XCTAssertEqual(row.emphasis, expected) }
                for row in projection.splitRight.rows { XCTAssertEqual(row.emphasis, expected) }
                print("AUDIT_DIFF_SHARED_TOKENS tokens=\(tokenCount) pairs=\(lineCount) elapsedMs=\(elapsed)")
            }
        }
    }

    func testDenseIntralineProjectionTokenBoundaryCosts() throws {
        for tokenCount in [399, 400, 401] {
            for lineCount in [1, 100, 1_000] {
                let old = String(repeating: String(repeating: "+", count: tokenCount) + "\n",
                                 count: lineCount)
                let new = String(repeating: String(repeating: "-", count: tokenCount) + "\n",
                                 count: lineCount)
                let core = try XCTUnwrap(DiffCore.fromVerifiedOperations(
                    oldText: old, newText: new,
                    operations: [.delete(oldStart: 0, count: lineCount),
                                 .insert(newStart: 0, count: lineCount)]))
                let started = CFAbsoluteTimeGetCurrent()
                let result = DiffComputation.review(core: core, revealedLines: [])
                let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
                XCTAssertEqual(result.unified.rows.filter { $0.kind == .removed }.count, lineCount)
                XCTAssertEqual(result.unified.rows.filter { $0.kind == .added }.count, lineCount)
                XCTAssertEqual(result.splitLeft.rows.count, lineCount)
                XCTAssertEqual(result.splitRight.rows.count, lineCount)
                XCTAssertTrue(result.unified.rows.allSatisfy { $0.emphasis.isEmpty })
                print("AUDIT_DIFF_DENSE_PROJECTION tokens=\(tokenCount) pairs=\(lineCount) elapsedMs=\(elapsed)")
            }
        }
    }

    func testCancelledDenseTokenMyersStopsBeforeCompletingAllPairs() async throws {
        // Half the tokens remain equal, so the provably-noisy shortcut must
        // not suppress legitimate emphasis; cancellation must stop its Myers.
        let beforeLine = String(repeating: "+", count: 200)
            + String(repeating: "=", count: 199) + "\n"
        let afterLine = String(repeating: "-", count: 200)
            + String(repeating: "=", count: 199) + "\n"
        let count = 1_000
        let core = try XCTUnwrap(DiffCore.fromVerifiedOperations(
            oldText: String(repeating: beforeLine, count: count),
            newText: String(repeating: afterLine, count: count),
            operations: [.delete(oldStart: 0, count: count),
                         .insert(newStart: 0, count: count)]
        ))
        let compute = Task.detached(priority: .utility) {
            DiffComputation.review(core: core, revealedLines: [])
        }
        try await Task.sleep(for: .milliseconds(40))
        let cancelledAt = Date()
        compute.cancel()
        _ = await compute.value
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 0.8,
                          "Cancelled dense intraline Myers must not consume seconds of stale CPU")
    }

    func testFiveThroughThirtyTwoMiBSidesKeepExactSingleLineMutation() throws {
        // Above 5 MiB is an isolated algorithm probe, not a product capacity release.
        for sizeMiB in [5, 8, 16, 32] {
            for rowCount in [1_000, 24_000, 100_000] {
                try autoreleasepool {
                    let bytes = sizeMiB << 20
                    let rowWidth = bytes / rowCount
                    let extra = bytes % rowCount
                    let payload = String(repeating: "a", count: rowWidth - 9)
                    let oldRows = (0..<rowCount).map { row in
                        String(format: "%08d", row) + payload
                            + (row < extra ? "b" : "")
                    }
                    var newRows = oldRows
                    let middle = rowCount / 2
                    newRows[middle].replaceSubrange(
                        newRows[middle].startIndex..<newRows[middle].index(
                            newRows[middle].startIndex, offsetBy: 8),
                        with: "changed!"
                    )
                    let oldText = oldRows.joined(separator: "\n") + "\n"
                    let newText = newRows.joined(separator: "\n") + "\n"
                    XCTAssertEqual(oldText.utf8.count, bytes)
                    XCTAssertEqual(newText.utf8.count, bytes)
                    let start = CFAbsoluteTimeGetCurrent()
                    let core = try XCTUnwrap(DiffCore.computeIfActive(
                        oldText: oldText, newText: newText, cancellation: { false }
                    ))
                    let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1_000
                    XCTAssertEqual(core.oldLines.count, rowCount)
                    XCTAssertEqual(core.newLines.count, rowCount)
                    XCTAssertFalse(core.oldMissingNewline)
                    XCTAssertFalse(core.newMissingNewline)
                    XCTAssertEqual(core.ops, [
                        .equal(oldStart: 0, newStart: 0, count: middle),
                        .delete(oldStart: middle, count: 1),
                        .insert(newStart: middle, count: 1),
                        .equal(oldStart: middle + 1, newStart: middle + 1,
                               count: rowCount - middle - 1)
                    ])
                    // Verify the line splitter's complete bytes, not just hunk counts.
                    XCTAssertEqual(core.oldLines.map(\.text).joined(separator: "\n") + "\n", oldText)
                    XCTAssertEqual(core.newLines.map(\.text).joined(separator: "\n") + "\n", newText)
                    var usage = rusage()
                    _ = getrusage(RUSAGE_SELF, &usage)
                    print("P3_DIFF_CAPACITY size_mib=\(sizeMiB) rows=\(rowCount) "
                          + "side_bytes=\(bytes) compute_ms=\(elapsed) "
                          + "process_peak_rss_mib=\(Double(usage.ru_maxrss) / 1_048_576)")
                }
            }
        }
    }

    func testIntralineEmphasisAgreesAcrossUnifiedSplitAndEditableGhosts() {
        let source = "start\n"
            + (0..<180).map {
                "let name\($0) = alpha beta gamma delta old🚀 // stable\n"
            }.joined()
            + "tail\n"
        let changed = "start\n"
            + (0..<180).map {
                "let name\($0) = alpha beta gamma delta new👩‍🚀 // stable\n"
            }.joined()
            + "inserted extra\n" + "tail\n"
        let variants = [
            (source, changed),
            ("a\r\nb🚀 old\r\nc", "a\r\nb👩‍🚀 new\r\nc\n"),
            ("first\nsecond\nthird\n", "first\nreplaced\n"),
        ]
        for (before, after) in variants {
            let core = DiffCore.compute(oldText: before, newText: after)
            let projection = DiffComputation.build(core: core, revealedLines: nil)
            let splitOld = Dictionary(uniqueKeysWithValues:
                projection.splitLeft.rows.compactMap { row -> (Int, [NSRange])? in
                    guard row.kind == .removed, let line = row.oldLine else { return nil }
                    return (line, row.emphasis)
                })
            let splitNew = Dictionary(uniqueKeysWithValues:
                projection.splitRight.rows.compactMap { row -> (Int, [NSRange])? in
                    guard row.kind == .added, let line = row.newLine else { return nil }
                    return (line, row.emphasis)
                })
            var ghostOld: [Int: [NSRange]] = [:]
            for ghost in projection.editState.ghosts {
                for (index, line) in ghost.lines.enumerated() {
                    ghostOld[ghost.firstOldLine + index] = line.emphasis
                }
            }
            var added: [Int] = []
            for row in projection.unified.rows {
                if row.kind == .removed, let line = row.oldLine {
                    XCTAssertEqual(row.emphasis, splitOld[line])
                    XCTAssertEqual(row.emphasis, ghostOld[line])
                }
                if row.kind == .added, let line = row.newLine {
                    XCTAssertEqual(row.emphasis, splitNew[line])
                    XCTAssertEqual(row.emphasis,
                                   projection.editState.addedEmphasis[line - 1] ?? [])
                    added.append(line - 1)
                }
            }
            XCTAssertEqual(projection.editState.addedLines, added)
        }

        let core = DiffCore.compute(oldText: source, newText: changed)
        var elapsed: [Double] = []
        for _ in 0..<7 {
            let start = CFAbsoluteTimeGetCurrent()
            _ = DiffComputation.build(core: core, revealedLines: nil)
            elapsed.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
        }
        elapsed.sort()
        print("AUDIT_DIFF_INTRA_BLOCK pairs=180 medianMs=\(elapsed[3]) worstMs=\(elapsed[6])")
    }


    @MainActor
    func testIndexedGitLinesMatchRawUTF16BoundariesInBothStorageKinds() {
        let pieces = ["\n", "\r", "\r\n", "a", "é", "e\u{301}", "甲", "𝄞", "\u{2028}", "\u{85}", "🧑‍💻", "\0"]
        var state: UInt64 = 374
        let chunkBoundaries = [4_094, 4_095, 4_096, 8_191].map {
            String(repeating: "a", count: $0) + "👩\r\n\u{2028}尾\0\n末\r"
        }
        let fixtures = ["", "\n\n", "\r", "\r\n\r", "a\r\nb🚀\u{2028}\r"] + chunkBoundaries + (0..<240).map { count in
            (0..<(count % 47)).map { _ in
                state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
                return pieces[Int((state >> 32) % UInt64(pieces.count))]
            }.joined()
        }
        for original in fixtures {
            let storage = NSTextStorage(string: original)
            for text in [original, storage.string] {
                let units = Array(text.utf16)
                var start = 0
                var ranges: [Range<Int>] = []
                for (end, unit) in units.enumerated() where unit == 10 {
                    ranges.append(start..<end)
                    start = end + 1
                }
                if start < units.count { ranges.append(start..<units.count) }
                for normalize in [false, true] {
                    let (rows, trailing) = DiffLineSplitter.lines(of: text, normalizingCRLF: normalize)
                    XCTAssertEqual(trailing, units.last == 10)
                    XCTAssertEqual(rows.count, ranges.count)
                    for (index, range) in ranges.enumerated().reversed() {
                        guard index < rows.count else { continue }
                        var expected = units[range]
                        if normalize, range.upperBound < units.count, expected.last == 13 {
                            expected = expected.dropLast()
                        }
                        XCTAssertEqual(Array(rows[index].text.utf16), Array(expected))
                        XCTAssertEqual(rows[index].utf16Range, NSRange(range))
                    }
                }
            }
        }
    }

    func testLargeUTF8GitLineSplitterRetainsScalarAndUTF16Ranges() {
        let source = (0..<24_000).map { "let value\($0) = \($0)\n" }.joined()
        var samples: [Double] = []
        for _ in 0..<9 {
            let start = CFAbsoluteTimeGetCurrent()
            let lines = DiffLineSplitter.lines(of: source)
            samples.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertEqual(lines.lines.count, 24_000)
            XCTAssertTrue(lines.hasTrailingNewline)
        }
        samples.sort()
        print("AUDIT_GIT_LINE_SPLIT lines=24000 medianMs=\(samples[4]) worstMs=\(samples[8])")
        let special = "甲👩‍🚀\r\n你\u{2028}好\n孤\r独\n尾行"
        let chunks = DiffLineSplitter.lines(of: special)
        XCTAssertFalse(chunks.hasTrailingNewline)
        XCTAssertEqual(chunks.lines.map { String($0.text) },
                       ["甲👩‍🚀\r", "你\u{2028}好", "孤\r独", "尾行"])
        let nsSpecial = special as NSString
        for line in chunks.lines {
            XCTAssertEqual(nsSpecial.substring(with: line.utf16Range), String(line.text))
        }
    }
}

final class DiffEngineCorrectnessTests: DiffEngineFixture {
    func testBaselineRevelationsSurviveNewEditsAndSplitUnchangedRunIntoTwoFolds() {
        let original = (0..<1_200).map { "line \($0)\n" }.joined()
        let modified = original.replacingOccurrences(of: "line 150\n", with: "changed 150\n")
            .replacingOccurrences(of: "line 1050\n", with: "changed 1050\n")
        let core = DiffCore.compute(oldText: original, newText: modified)
        let revealed = 500..<506
        let projected = DiffComputation.build(core: core, revealedLines: [revealed])
        let originalRanges = projected.unified.rows.compactMap(\.collapsed)
            .map(\.baselineRange)
        XCTAssertTrue(originalRanges.contains { $0.upperBound == revealed.lowerBound })
        XCTAssertTrue(originalRanges.contains { $0.lowerBound == revealed.upperBound })
        for line in revealed {
            XCTAssertTrue(projected.unified.rows.contains { $0.oldLine == line + 1 },
                          "Explicitly revealed original line \(line) must stay visible")
        }
        XCTAssertEqual(projected.splitLeft.rows.count, projected.splitRight.rows.count)
        XCTAssertEqual(projected.unified.rows.compactMap(\.collapsed),
                       projected.splitLeft.rows.compactMap(\.collapsed))

        let updated = modified.replacingOccurrences(of: "line 300\n", with: "changed 300\n")
        let edited = DiffComputation.build(
            core: .compute(oldText: original, newText: updated), revealedLines: [revealed]
        )
        for line in revealed {
            XCTAssertTrue(edited.unified.rows.contains { $0.oldLine == line + 1 })
        }
        XCTAssertTrue(edited.unified.rows.contains { $0.collapsed?.baselineRange.contains(900) == true })
        XCTAssertEqual(edited.splitLeft.rows.count, edited.splitRight.rows.count)
        XCTAssertEqual(edited.unified.rows.compactMap(\.collapsed),
                       edited.splitRight.rows.compactMap(\.collapsed))
    }

    func testRepeatedLongDocumentKeepsEveryRealUnchangedRunAroundHundredsOfEdits() {
        // Neither side has a unique shared line; the ordinary patience and
        // bounded Myers paths must not collapse the whole document into one
        // delete/insert when there are verified in-place equal runs.
        let count = 32_768
        var before = [String](repeating: "same", count: count)
        var after = before
        var modified = 0
        for row in stride(from: 13, to: count - 13, by: 97) {
            before[row] = "old"
            after[row] = "new"
            modified += 1
        }
        let old = DiffLineSplitter.lines(of: before.joined(separator: "\n") + "\n").lines
        let new = DiffLineSplitter.lines(of: after.joined(separator: "\n") + "\n").lines
        XCTAssertEqual(old.count, count)
        XCTAssertEqual(new.count, count)
        let ops = DiffEngine.lineOps(old: old, new: new)
        var oldCursor = 0
        var newCursor = 0
        var matched = 0
        var deleted = 0
        var inserted = 0
        for op in ops {
            switch op {
            case .equal(let oldStart, let newStart, let length):
                XCTAssertEqual(oldStart, oldCursor)
                XCTAssertEqual(newStart, newCursor)
                for i in 0..<length {
                    XCTAssertEqual(old[oldStart + i].text, new[newStart + i].text)
                }
                matched += length
                oldCursor += length
                newCursor += length
            case .delete(let oldStart, let length):
                XCTAssertEqual(oldStart, oldCursor)
                deleted += length
                oldCursor += length
            case .insert(let newStart, let length):
                XCTAssertEqual(newStart, newCursor)
                inserted += length
                newCursor += length
            }
        }
        XCTAssertEqual(oldCursor, count)
        XCTAssertEqual(newCursor, count)
        XCTAssertEqual(matched, count - modified,
                       "Verified unchanged rows must not be swallowed by a coarse whole-document replacement")
        XCTAssertEqual(deleted, modified)
        XCTAssertEqual(inserted, modified)

        var checks = 0
        XCTAssertNil(DiffEngine.lineOpsIfActive(old: old, new: new) {
            checks += 1
            return checks >= 8
        }, "Cancellation must stop the same real alignment path")
    }

    func testRepeatedUnicodeRowsWithNetZeroInsertionDeletionNeverClaimFalseEquality() {
        let count = 24_000
        var oldRows = [String](repeating: "重复👩‍💻\r", count: count)
        for row in stride(from: 20, to: count - 20, by: 131) {
            oldRows[row] = "原始🐈\r"
        }
        var newRows = oldRows
        for row in stride(from: 20, to: count - 20, by: 131) {
            newRows[row] = "修改🐈\r"
        }
        newRows.remove(at: 200)
        newRows.insert("新增中文🐈\r", at: 12_000)
        let oldText = oldRows.joined(separator: "\n") + "\n"
        let newText = newRows.joined(separator: "\n") + "\n"
        let old = DiffLineSplitter.lines(of: oldText).lines
        let new = DiffLineSplitter.lines(of: newText).lines
        XCTAssertEqual(old.count, count)
        XCTAssertEqual(new.count, count)
        let ops = DiffEngine.lineOps(old: old, new: new)
        var result: [Substring] = []
        result.reserveCapacity(new.count)
        var oldCursor = 0
        var newCursor = 0
        for op in ops {
            switch op {
            case .equal(let i, let j, let length):
                XCTAssertEqual(i, oldCursor)
                XCTAssertEqual(j, newCursor)
                for offset in 0..<length {
                    XCTAssertEqual(old[i + offset].text, new[j + offset].text)
                    result.append(old[i + offset].text)
                }
                oldCursor += length
                newCursor += length
            case .delete(let i, let length):
                XCTAssertEqual(i, oldCursor)
                oldCursor += length
            case .insert(let j, let length):
                XCTAssertEqual(j, newCursor)
                result.append(contentsOf: new[j..<(j + length)].map(\.text))
                newCursor += length
            }
        }
        XCTAssertEqual(oldCursor, old.count)
        XCTAssertEqual(newCursor, new.count)
        XCTAssertEqual(result, new.map(\.text),
                       "The edit script must reconstruct exact unicode/CRLF rows")
        XCTAssertTrue(ops.contains { if case .equal = $0 { return true }; return false })
    }

    func testCancellableLineDiffStopsWithinLongRepeatedSourceWithoutChangingPureResults() {
        let source = (0..<12_000).map { "let line\($0) = content\n" }.joined()
        let modified = source.replacingOccurrences(of: "let line11000 = content\n",
                                                    with: "let line11000 = changed\n")
        let oldLines = DiffLineSplitter.lines(of: source).lines
        let newLines = DiffLineSplitter.lines(of: modified).lines
        let baseline = DiffEngine.lineOps(old: oldLines, new: newLines)
        var checks = 0
        let canceled = DiffEngine.lineOpsIfActive(old: oldLines, new: newLines) {
            checks += 1
            return checks >= 4
        }
        XCTAssertNil(canceled,
                     "Cancelling in the middle of a long common prefix must stop the actual Diff engine")
        XCTAssertGreaterThanOrEqual(checks, 4)
        let active = DiffEngine.lineOpsIfActive(old: oldLines, new: newLines) { false }
        XCTAssertEqual(active, baseline,
                       "An active cancel-aware path must produce exactly the old pure diff")
    }

    func testCancellableCoreMatchesPureDiffForUnicodeNewlinesAndLargeFiles() {
        let long = (0..<24_000).map { "let value\($0) = \($0)\n" }.joined()
        let cases = [
            ("", ""),
            ("", "added\n"),
            ("gone", ""),
            ("a\r\nb\r\nc", "a\r\nnew\r\nc\n"),
            ("é\n👩‍🚀\nend", "e\u{301}\n👩‍🚀\nend\n"),
            ("first\nsecond\nlast", "first\nchanged\nlast\n"),
            (long, long.replacingOccurrences(of: "let value12000 = 12000\n",
                                              with: "let value12000 = -1\n"))
        ]
        for (old, new) in cases {
            let expected = DiffCore.compute(oldText: old, newText: new)
            let active = DiffCore.computeIfActive(oldText: old, newText: new) { false }
            XCTAssertEqual(active?.ops, expected.ops)
            XCTAssertEqual(active?.oldMissingNewline, expected.oldMissingNewline)
            XCTAssertEqual(active?.newMissingNewline, expected.newMissingNewline)
            XCTAssertEqual(active?.oldLines.map(\.utf16Range), expected.oldLines.map(\.utf16Range))
            XCTAssertEqual(active?.newLines.map(\.utf16Range), expected.newLines.map(\.utf16Range))
        }
        XCTAssertNil(DiffCore.computeIfActive(oldText: long, newText: long) { true },
                     "An already-cancelled request must never return a partial DiffCore")
    }

    func testCancellableLineDiffInterruptsDenseMyersAndPatiencePaths() {
        let cases = [
            ((0..<1_600).map { _ in "old\n" }.joined(),
             (0..<1_600).map { _ in "new\n" }.joined()),
            ((0..<2_000).map { "old\($0)\n" }.joined(),
             (0..<2_000).map { "new\($0)\n" }.joined())
        ]
        for (old, new) in cases {
            let oldLines = DiffLineSplitter.lines(of: old).lines
            let newLines = DiffLineSplitter.lines(of: new).lines
            var totalChecks = 0
            let active = DiffEngine.lineOpsIfActive(old: oldLines, new: newLines) {
                totalChecks += 1
                return false
            }
            XCTAssertEqual(active, DiffEngine.lineOps(old: oldLines, new: newLines))
            XCTAssertGreaterThan(totalChecks, 10)
            var canceledChecks = 0
            let interrupted = DiffEngine.lineOpsIfActive(old: oldLines, new: newLines) {
                canceledChecks += 1
                return canceledChecks >= totalChecks / 2
            }
            XCTAssertNil(interrupted, "A canceled expensive diff cannot publish partial line ops")
            XCTAssertGreaterThan(canceledChecks, 1)
            XCTAssertLessThan(canceledChecks, totalChecks)
        }
    }

    func testEditableProjectionKeepsExactFoldCoordinatesAndOnlyBuildsTheNativeSplitBaseline() throws {
        func lines(_ prefix: String) -> String {
            (0..<150).map { "\(prefix) \($0) 👩‍🚀\r\n" }.joined()
        }
        let old = "drop first\r\n" + lines("A") + "drop interior\r\n"
            + lines("B") + "drop near end\r\n" + lines("C") + "old ending"
        let new = lines("A") + "插入一\r\n插入二\r\n"
            + lines("B") + lines("C") + "新 ending\r\n"
        let pairs = [(old, new), (new, old), (old, ""), ("", new), (old, old)]
        func signatures(_ document: DiffSideDocument) -> [String] {
            zip(document.rows, document.lineStartOffsets).map { row, offset in
                "\(row.kind)/\(row.oldLine ?? -1)/\(row.newLine ?? -1)/\(row.source)/"
                    + "\(row.sourceRange)/\(row.emphasis)/\(row.missingNewline)/"
                    + "\(String(describing: row.collapsed))/\(offset)"
            }
        }
        for (before, after) in pairs {
            let core = DiffCore.compute(oldText: before, newText: after)
            for revealed: [Range<Int>]? in [nil, [], [25..<38, 160..<200, 305..<312]] {
                let review = DiffComputation.review(core: core, revealedLines: revealed)
                let unified = DiffComputation.editing(core: core, revealedLines: revealed, split: false)
                let split = DiffComputation.editing(core: core, revealedLines: revealed, split: true)
                let nativeBaseline = try XCTUnwrap(split.split).left
                XCTAssertNil(unified.split)
                XCTAssertEqual(unified.folds, DiffEditFold.sourceFolds(
                    in: review.unified, lineCount: core.newLines.count))
                XCTAssertEqual(unified.folds, split.folds)
                XCTAssertEqual(unified.lineCount, core.newLines.count)
                XCTAssertEqual(unified.state.addedLines, split.state.addedLines)
                XCTAssertEqual(unified.state.addedEmphasis, split.state.addedEmphasis)
                XCTAssertTrue(split.state.ghosts.isEmpty)
                XCTAssertEqual(signatures(nativeBaseline), signatures(review.splitLeft))
                XCTAssertEqual(Data(nativeBaseline.text.utf8), Data(review.splitLeft.text.utf8))
                let ghostRanges = unified.state.ghosts.flatMap { $0.lines.map(\.sourceRange) }
                let actualRemovalRanges = review.unified.rows.filter { $0.kind == .removed }.map(\.sourceRange)
                XCTAssertEqual(ghostRanges, actualRemovalRanges)
            }
        }
    }

    func testEditableSplitPaddingMatchesTheFullSplitAcrossLineChanges() {
        let long = (0..<900).map { "line \($0)\n" }.joined()
        let variants: [(String, String)] = [
            ("", ""),
            ("", "added\n"),
            ("first\nsecond\nthird\n", ""),
            ("one\ntwo\n", "one\nnew\ntwo\n"),
            ("one\ntwo\n", "one\n"),
            ("one\ntwo\nthree\n", "one\nupdated\n"),
            ("a\r\nb\r\nc", "a\r\nnew\r\nc\n"),
            (long, long.replacingOccurrences(of: "line 400\n", with: "replacement\n")
                .replacingOccurrences(of: "line 700\n", with: "")),
        ]
        for (old, new) in variants {
            let core = DiffCore.compute(oldText: old, newText: new)
            let original = DiffComputation.build(core: core, revealedLines: nil)
            var offset = 0
            var expected: [Int: Int] = [:]
            for row in original.splitRight.rows {
                if row.kind == .filler { expected[offset, default: 0] += 1 }
                else { offset += 1 }
            }
            XCTAssertEqual(DiffComputation.editing(core: core, revealedLines: nil, split: true).split?.padding, expected)
            XCTAssertEqual(original.splitLeft.rows.count, original.splitRight.rows.count)
        }
    }

    func testSeededUnicodeAndNewlineDiffsPreserveAllOriginalByteAndRowRanges() {
        var seed: UInt64 = 0x5A17E20261017
        func next(_ max: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed % UInt64(max))
        }
        let alphabet = [
            "a", "b", "甲", "👩‍👩‍👧", "é", "e\u{301}", " ", "\t", "\r", "\n",
            "\r\n", "\u{0085}", "\u{2028}", "\u{2029}", "_",
        ]
        func source() -> String {
            (0..<next(75)).map { _ in alphabet[next(alphabet.count)] }.joined()
        }
        func check(_ old: String, _ new: String, caseID: Int) {
            let core = DiffCore.compute(oldText: old, newText: new)
            let nativeOld = old as NSString
            let nativeNew = new as NSString
            for (value, lines, missingNewline) in [
                (old, core.oldLines, core.oldMissingNewline),
                (new, core.newLines, core.newMissingNewline)
            ] {
                let expected = value as NSString
                let text = lines.enumerated().map { index, line -> String in
                    XCTAssertEqual(expected.substring(with: line.utf16Range), String(line.text),
                                   "case \(caseID), line \(index)")
                    return String(line.text) + (index < lines.count - 1 ||
                        value.unicodeScalars.last == "\n" ? "\n" : "")
                }.joined()
                XCTAssertEqual(Data(text.utf8), Data(value.utf8), "case \(caseID)")
                _ = missingNewline
            }

            var oldCursor = 0
            var newCursor = 0
            for operation in core.ops {
                switch operation {
                case .equal(let oldStart, let newStart, let count):
                    XCTAssertEqual(oldStart, oldCursor, "old cursor case \(caseID)")
                    XCTAssertEqual(newStart, newCursor, "new cursor case \(caseID)")
                    for index in 0..<count {
                        XCTAssertTrue(core.oldLines[oldStart + index].text.utf8.elementsEqual(
                            core.newLines[newStart + index].text.utf8
                        ), "equal op must be byte-identical")
                    }
                    oldCursor += count
                    newCursor += count
                case .delete(let start, let count):
                    XCTAssertEqual(start, oldCursor, "delete case \(caseID)")
                    oldCursor += count
                case .insert(let start, let count):
                    XCTAssertEqual(start, newCursor, "insert case \(caseID)")
                    newCursor += count
                }
            }
            XCTAssertEqual(oldCursor, core.oldLines.count, "case \(caseID)")
            XCTAssertEqual(newCursor, core.newLines.count, "case \(caseID)")

            let display = DiffComputation.build(core: core, revealedLines: nil)
            XCTAssertEqual(display.splitLeft.rows.count, display.splitRight.rows.count)
            for document in [display.unified, display.splitLeft, display.splitRight] {
                let documentLines = DiffLineSplitter.lines(of: document.text).lines
                XCTAssertEqual(document.rows.count, documentLines.count, "case \(caseID)")
                XCTAssertEqual(document.lineStartOffsets.count, document.rows.count)
                for (index, row) in document.rows.enumerated() {
                    guard index < documentLines.count else { continue }
                    XCTAssertEqual(document.lineStartOffsets[index],
                                   documentLines[index].utf16Range.location)
                    let original: NSString
                    switch row.source {
                    case .old: original = nativeOld
                    case .new: original = nativeNew
                    case .none: continue
                    }
                    let source = row.sourceRange
                    XCTAssertLessThanOrEqual(source.location + source.length, original.length)
                    XCTAssertEqual(String(documentLines[index].text),
                                   original.substring(with: source),
                                   "rendered row differs at case \(caseID), row \(index)")
                    for emphasis in row.emphasis {
                        XCTAssertGreaterThanOrEqual(emphasis.location, 0)
                        XCTAssertLessThanOrEqual(emphasis.location + emphasis.length, source.length)
                    }
                }
            }
        }
        for caseID in 0..<500 {
            check(source(), source(), caseID: caseID)
        }
        let large = (0..<820).map { "same\($0)\n" }.joined()
        check(large, large.replacingOccurrences(of: "same", with: "changed"), caseID: 500)
        check(large, "first\n" + large + "last\n", caseID: 501)
    }

    func testVerifiedGitHunksSupplyCompleteReusableDiffOperations() throws {
        let oldOID = String(repeating: "a", count: 40)
        let newOID = String(repeating: "b", count: 40)
        let old = (0..<24_000).map { "let value\($0) = \($0)\n" }.joined()
        var rows = (0..<24_000).map { "let value\($0) = \($0)\n" }
        rows[12_000] = "let value12000 = -1\n"
        rows[19_000] = "let value19000 = -2\n"
        let modified = rows.joined()
        let patch = """
        diff --git a/large.swift b/large.swift
        index \(oldOID)..\(newOID) 100644
        --- a/large.swift
        +++ b/large.swift
        @@ -12001 +12001 @@
        -let value12000 = 12000
        +let value12000 = -1
        @@ -19001 +19001 @@
        -let value19000 = 19000
        +let value19000 = -2
        """
        let comparison = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: old, worktree: modified, patch: patch,
            oldOID: oldOID, newOID: newOID
        ))
        let core = try XCTUnwrap(comparison.verifiedCore(),
                                  "Verified Git hunks should provide complete line operations")
        XCTAssertEqual(core.ops, DiffCore.compute(oldText: comparison.old,
                                                   newText: comparison.new).ops)
        XCTAssertEqual(core.newLines.count, 24_000)
        XCTAssertEqual(DiffComputation.build(core: core, revealedLines: []).unified.rows
            .filter { $0.kind == .added }.count, 2)
    }

    func testGitWorktreeProjectionKeepsOneBaselineAcrossReviewAndEditing() throws {
        let old = "alpha\nold\nlast\n"
        let edited = "alpha\r\nnew\r\nlast\r\n"
        let oldOID = String(repeating: "a", count: 40)
        let newOID = String(repeating: "b", count: 40)
        let cleanCheckout = "alpha\r\nold\r\nlast\r\n"
        XCTAssertEqual(GitWorktreeComparison.resolve(
            old: old, worktree: cleanCheckout, patch: "",
            oldOID: oldOID, newOID: oldOID
        )?.old, cleanCheckout)
        let patch = """
        diff --git a/file b/file
        index \(oldOID)..\(newOID) 100644
        --- a/file
        +++ b/file
        @@ -2 +2 @@
        -old
        +new
        """
        let comparison = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: old, worktree: edited, patch: patch,
            oldOID: oldOID, newOID: newOID
        ))
        try assertVerifiedHunksAgreeWithOriginalDiff(comparison)
        let baseline = comparison.old
        XCTAssertEqual(baseline, "alpha\r\nold\nlast\r\n")
        let expected: [DiffLineOp] = [
            .equal(oldStart: 0, newStart: 0, count: 1),
            .delete(oldStart: 1, count: 1),
            .insert(newStart: 1, count: 1),
            .equal(oldStart: 2, newStart: 2, count: 1),
        ]
        XCTAssertEqual(DiffCore.compute(oldText: baseline, newText: edited).ops, expected)
        XCTAssertEqual(DiffCore.compute(
            oldText: baseline, newText: "alpha\r\nnewer\r\nlast\r\n"
        ).ops, expected, "Editing must reuse the exact same comparison baseline")
        XCTAssertNil(GitWorktreeComparison.resolve(
            old: old, worktree: edited, patch: patch,
            oldOID: newOID, newOID: newOID
        ), "Changing the index between reads must not reinterpret the old blob")
        XCTAssertNil(GitWorktreeComparison.resolve(
            old: old, worktree: edited, patch: patch,
            oldOID: oldOID, newOID: oldOID
        ), "Changing the worktree between reads must not reinterpret the patch")
        XCTAssertEqual(old, "alpha\nold\nlast\n", "Original stored blob must stay untouched")
    }

    @MainActor
    func testVerifiedProjectionKeepsMixedCRLFAndExactRangesAcrossSeparateHunks() throws {
        let prefix = String(repeating: "keep 👋 ", count: 2_000)
        let interior = "甲\u{2028}e\u{301}"
        let original = "\(prefix)\ncontext\nold A\n\(interior)\n\nold B\n尾"
        let worktree = "\(prefix)\r\ncontext\r\nnew A\r\n\(interior)\r\n\r\nnew B\n尾"
        let projectedOld = "\(prefix)\r\ncontext\nold A\n\(interior)\r\n\r\nold B\n尾"
        let canonical = "\(prefix)\ncontext\nnew A\n\(interior)\n\nnew B\n尾"
        let oldID = String(repeating: "a", count: 40)
        let newID = String(repeating: "b", count: 40)
        let patch = """
        diff --git a/sample b/sample
        index \(oldID)..\(newID) 100644
        --- a/sample
        +++ b/sample
        @@ -2,2 +2,2 @@
         context
        -old A
        +new A
        @@ -6 +6 @@
        -old B
        +new B
        """
        let oldStorage = NSTextStorage(string: original), rawStorage = NSTextStorage(string: worktree)
        XCTAssertFalse(rawStorage.string.isContiguousUTF8)
        for (old, raw) in [(original, worktree), (oldStorage.string, rawStorage.string)] {
            let result = try XCTUnwrap(GitWorktreeComparison.resolve(
                old: old, worktree: raw, patch: patch, oldOID: oldID, newOID: newID
            ))
            XCTAssertTrue(result.old.utf8.elementsEqual(projectedOld.utf8))
            XCTAssertTrue(result.new.utf8.elementsEqual(worktree.utf8))
            XCTAssertTrue(try XCTUnwrap(result.canonicalNew).text.utf8.elementsEqual(canonical.utf8))
            XCTAssertNil(result.editBaseline)
            let verified = try XCTUnwrap(result.verifiedCore())
            XCTAssertEqual(verified.ops, [
                .equal(oldStart: 0, newStart: 0, count: 2),
                .delete(oldStart: 2, count: 1), .insert(newStart: 2, count: 1),
                .equal(oldStart: 3, newStart: 3, count: 2),
                .delete(oldStart: 5, count: 1), .insert(newStart: 5, count: 1),
                .equal(oldStart: 6, newStart: 6, count: 1),
            ])
        }
    }

    func testGitProjectionKeepsNonTextChangesAndCleanFilterEquivalence() throws {
        let old = "first\nsecond\n"
        let checkout = "first\r\nsecond\r\n"
        let oldOID = String(repeating: "a", count: 40)
        let newOID = String(repeating: "b", count: 40)
        let patch = """
        diff --git a/raw.txt b/raw.txt
        index \(oldOID)..\(newOID) 100644
        @@ -1,2 +1,2 @@
        -first
        -second
        +first
        +second
        """
        let comparison = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: old, worktree: checkout, patch: patch,
            oldOID: oldOID, newOID: newOID
        ))
        try assertVerifiedHunksAgreeWithOriginalDiff(comparison)
        let baseline = comparison.old
        XCTAssertEqual(baseline, old, "-text does not normalize CRLF")
        let ops = DiffCore.compute(oldText: baseline, newText: checkout).ops
        XCTAssertEqual(ops.filter { if case .equal = $0 { false } else { true } }.count, 2)
        let filtered = "first\nTRANSIENT\nsecond\n"
        XCTAssertEqual(GitWorktreeComparison.resolve(
            old: old, worktree: filtered, patch: "",
            oldOID: oldOID, newOID: oldOID
        )?.old, filtered, "Git can clean entire lines without changing its stored blob")
        XCTAssertNil(GitWorktreeComparison.resolve(
            old: old, worktree: filtered, patch: "",
            oldOID: oldOID, newOID: newOID
        ))
        XCTAssertNil(GitWorktreeComparison.resolve(
            old: old, worktree: checkout,
            patch: "diff --git a/a b/a\ndiff --git a/b b/b\n",
            oldOID: oldOID, newOID: newOID
        ))
        let noninvertible = """
        diff --git a/file b/file
        index \(oldOID)..\(newOID) 100644
        @@ -1 +1 @@
        -first
        +cleaned first
        """
        let canonical = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: old, worktree: old, patch: noninvertible,
            oldOID: oldOID, newOID: newOID
        ))
        try assertVerifiedHunksAgreeWithOriginalDiff(canonical)
        XCTAssertEqual(canonical.old, old)
        XCTAssertEqual(canonical.new, "cleaned first\nsecond\n")
        XCTAssertEqual(canonical.editBaseline, old,
                       "Filtered Review must not silently change what Edit saves")
    }

    func testGitCanonicalReviewPatchHandlesMultipleHunksUnicodeAndNoFinalNewline() throws {
        let old = "first\nmiddle\nlast"
        let changedFirst = "👩🏽‍🔬\u{2028}甲"
        let changedLast = "e\u{301}乙"
        let raw = "\(changedFirst)\nTRANSIENT\nmiddle\n\(changedLast)"
        let oldOID = String(repeating: "a", count: 40)
        let newOID = String(repeating: "b", count: 40)
        let patch = """
        diff --git a/x b/x
        index \(oldOID)..\(newOID) 100644
        --- a/x
        +++ b/x
        @@ -1 +1 @@
        -first
        +\(changedFirst)
        @@ -3 +3 @@
        -last
        \\ No newline at end of file
        +\(changedLast)
        \\ No newline at end of file
        """
        let result = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: old, worktree: raw, patch: patch,
            oldOID: oldOID, newOID: newOID
        ))
        try assertVerifiedHunksAgreeWithOriginalDiff(result)
        XCTAssertEqual(result.old, old)
        XCTAssertTrue(result.new.utf8.elementsEqual("\(changedFirst)\nmiddle\n\(changedLast)".utf8))
        XCTAssertTrue(try XCTUnwrap(result.editBaseline).utf8.elementsEqual(raw.utf8))
        XCTAssertEqual(DiffCore.compute(oldText: result.old, newText: result.new)
            .ops.filter { if case .equal = $0 { false } else { true } }.count, 4)
    }

    func testGitCanonicalReviewHandlesCompleteDeletionWithoutVirtualNewline() throws {
        let oldOID = String(repeating: "a", count: 40)
        let patch = """
        diff --git a/file b/file
        deleted file mode 100644
        index \(oldOID)..\(String(repeating: "0", count: 40))
        --- a/file
        +++ /dev/null
        @@ -1 +0,0 @@
        -gone
        """
        let content = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: "gone\n", worktree: "", patch: patch,
            oldOID: oldOID, newOID: String(repeating: "b", count: 40)
        ))
        try assertVerifiedHunksAgreeWithOriginalDiff(content)
        XCTAssertEqual(content.old, "gone\n")
        XCTAssertEqual(content.new, "", "Deleting the last line must not invent a trailing blank row")
        XCTAssertEqual(DiffCore.compute(oldText: content.old, newText: content.new)
            .ops.filter { if case .delete = $0 { true } else { false } }.count, 1)
    }

    func testGitModeOnlyPatchNeedsNoContentFallback() throws {
        let oid = String(repeating: "c", count: 40)
        let raw = "unchanged\r\n"
        let patch = """
        diff --git a/a.txt b/a.txt
        old mode 100644
        new mode 100755
        """
        let result = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: "unchanged\n", worktree: raw, patch: patch,
            oldOID: oid, newOID: oid
        ))
        XCTAssertEqual(result.old, raw)
        XCTAssertEqual(result.new, raw)
        XCTAssertNil(result.editBaseline)
        XCTAssertNil(result.verifiedCore(), "A mode-only patch has no verified content operations")
    }

    func testBinaryPatchMarkersInsideAddedTextDoNotRejectOrdinaryDiff() throws {
        let oldOID = String(repeating: "a", count: 40)
        let newOID = String(repeating: "b", count: 40)
        let actual = "Binary files a/x and b/x differ\nGIT binary patch\n"
        let patch = """
        diff --git a/x b/x
        index \(oldOID)..\(newOID) 100644
        --- a/x
        +++ b/x
        @@ -1 +1,2 @@
        -before
        +Binary files a/x and b/x differ
        +GIT binary patch
        """
        let content = try XCTUnwrap(GitWorktreeComparison.resolve(
            old: "before\n", worktree: actual, patch: patch,
            oldOID: oldOID, newOID: newOID
        ))
        XCTAssertEqual(content.old, "before\n")
        XCTAssertEqual(content.new, actual)
        XCTAssertNil(content.editBaseline)
        XCTAssertNil(GitWorktreeComparison.resolve(
            old: "before\n", worktree: actual,
            patch: "diff --git a/x b/x\nindex \(oldOID)..\(newOID) 100644\n"
                + "Binary files a/x and b/x differ\n",
            oldOID: oldOID, newOID: newOID
        ), "Actual binary metadata must still be rejected")
    }

    func testLargeRepeatedShiftStillProducesMinimalLineDiff() {
        let old = (0..<800).map { $0.isMultiple(of: 2) ? "A" : "B" }.joined(separator: "\n") + "\n"
        let new = (0..<800).map { $0.isMultiple(of: 2) ? "B" : "A" }.joined(separator: "\n") + "\n"
        let ops = DiffCore.compute(oldText: old, newText: new).ops
        let deleted = ops.reduce(0) { result, op in
            if case .delete(_, let count) = op { return result + count }
            return result
        }
        let inserted = ops.reduce(0) { result, op in
            if case .insert(_, let count) = op { return result + count }
            return result
        }
        XCTAssertEqual(deleted, 1)
        XCTAssertEqual(inserted, 1)
    }

    func testMatchingHashesAndUTF8LengthsDoNotHideByteDifferentRows() {
        let oldText = "unchanged\r\na\u{301}\u{323}\u{2028}body\nlast"
        let newText = "unchanged\r\na\u{323}\u{301}\u{2028}body\nlast"
        let old = DiffLineSplitter.lines(of: oldText).lines
        let new = DiffLineSplitter.lines(of: newText).lines
        XCTAssertEqual(old[1].text, new[1].text)
        XCTAssertEqual(old[1].text.hashValue, new[1].text.hashValue)
        XCTAssertEqual(old[1].text.utf8.count, new[1].text.utf8.count)
        XCTAssertFalse(DiffEngine.haveSameUTF8(oldText, newText))
        XCTAssertTrue(DiffEngine.haveSameUTF8(old[1].text, String(old[1].text)))
        XCTAssertEqual(DiffEngine.lineOps(old: old, new: new), [
            .equal(oldStart: 0, newStart: 0, count: 1),
            .delete(oldStart: 1, count: 1),
            .insert(newStart: 1, count: 1),
            .equal(oldStart: 2, newStart: 2, count: 1),
        ])
    }

    func testLFAndCRLFHaveExactUTF16OffsetsWithoutChangingOriginalBytes() {
        let value = "甲\r\nB👋\nC\rD\r\n"
        let result = DiffLineSplitter.lines(of: value)
        XCTAssertEqual(result.lines.map { String($0.text) }, ["甲\r", "B👋", "C\rD\r"])
        XCTAssertEqual(result.lines.map(\.utf16Range), [
            NSRange(location: 0, length: 2),
            NSRange(location: 3, length: 3),
            NSRange(location: 7, length: 4),
        ])
        XCTAssertTrue(result.hasTrailingNewline)
        XCTAssertEqual(DiffLineSplitter.lines(of: "").lines.count, 0)
        XCTAssertFalse(DiffLineSplitter.lines(of: "").hasTrailingNewline)
        XCTAssertEqual(DiffLineSplitter.lines(of: "\r").lines.map { String($0.text) }, ["\r"])
        XCTAssertFalse(DiffLineSplitter.lines(of: "\r").hasTrailingNewline)
        XCTAssertEqual(DiffLineSplitter.lines(of: "\n").lines.map { String($0.text) }, [""])
        XCTAssertTrue(DiffLineSplitter.lines(of: "\n").hasTrailingNewline)
    }

    func testCRLFLineDiffReconstructsOriginalBytesAndNativeRowNumbers() {
        let pairs = [
            ("", "\r\n"),
            ("a\r\nb\n", "a\r\nc\n"),
            ("x\r\ny\r\n", "x\r\nz\r\n"),
            ("x\r\n", "x\r"),
            ("中文👋\r\nlet café = 1\n", "中文👋\r\nlet cafe\u{301} = 1\n"),
            ("A\rB\nC\r\n", "A\rB\nD\r\n"),
        ]
        for (old, new) in pairs {
            let core = DiffCore.compute(oldText: old, newText: new)
            var oldIndexes: [Int] = []
            var newIndexes: [Int] = []
            for op in core.ops {
                switch op {
                case .equal(let a, let b, let count):
                    oldIndexes.append(contentsOf: a..<(a + count))
                    newIndexes.append(contentsOf: b..<(b + count))
                case .delete(let start, let count):
                    oldIndexes.append(contentsOf: start..<(start + count))
                case .insert(let start, let count):
                    newIndexes.append(contentsOf: start..<(start + count))
                }
            }
            func originalBytes(_ lines: DiffSourceLines, _ indexes: [Int], _ trailing: Bool) -> Data {
                var result = Data()
                for i in indexes {
                    result.append(contentsOf: lines[i].text.utf8)
                    if i != lines.count - 1 || trailing { result.append(10) }
                }
                return result
            }
            XCTAssertEqual(oldIndexes, Array(core.oldLines.indices), "old \(old.debugDescription)")
            XCTAssertEqual(newIndexes, Array(core.newLines.indices), "new \(new.debugDescription)")
            XCTAssertEqual(originalBytes(core.oldLines, oldIndexes, old.unicodeScalars.last == "\n"), Data(old.utf8))
            XCTAssertEqual(originalBytes(core.newLines, newIndexes, new.unicodeScalars.last == "\n"), Data(new.utf8))
        }

        let diff = DiffComputation.compute(oldText: "one\r\nold\r\nlast\n", newText: "one\r\nnew\r\nlast\n")
        XCTAssertEqual(diff.unified.rows.compactMap(\.oldLine), [1, 2, 3])
        XCTAssertEqual(diff.unified.rows.compactMap(\.newLine), [1, 2, 3])
        XCTAssertEqual(diff.splitLeft.rows.count, diff.splitRight.rows.count)
        XCTAssertEqual(diff.unified.rows.count, diff.unified.lineStartOffsets.count)
        XCTAssertNotEqual((diff.unified.text as NSString).range(of: "old\r").location, NSNotFound)
        XCTAssertNotEqual((diff.unified.text as NSString).range(of: "new\r").location, NSNotFound)
    }

    func testSyntheticNativeReviewTerminatesTheFinalCRLFRow() {
        let before = "old\r\n"
        let after = "new\r\n"
        let computation = DiffComputation.compute(oldText: before, newText: after)
        XCTAssertTrue(computation.unified.text.hasSuffix("new\r\n"))
        XCTAssertTrue(computation.splitRight.text.hasSuffix("new\r\n"))
        XCTAssertEqual(DiffLineSplitter.lines(of: after).lines.map { String($0.text) }, ["new\r"])
    }

    func testCanonicalEquivalentLinesRemainByteDifferentAndReconstructBothSides() {
        let old = "prefix\nlet café = 1\nsuffix\n"
        let new = "prefix\nlet cafe\u{301} = 1\nsuffix\n"
        let core = DiffCore.compute(oldText: old, newText: new)
        var reconstructedOld = Data()
        var reconstructedNew = Data()
        var changed = false
        for operation in core.ops {
            switch operation {
            case .equal(let oldStart, let newStart, let count):
                for offset in 0..<count {
                    let before = Data(core.oldLines[oldStart + offset].text.utf8)
                    let after = Data(core.newLines[newStart + offset].text.utf8)
                    XCTAssertEqual(before, after)
                    reconstructedOld.append(before + Data([10]))
                    reconstructedNew.append(before + Data([10]))
                }
            case .delete(let start, let count):
                changed = true
                for line in core.oldLines[start..<(start + count)] {
                    reconstructedOld.append(contentsOf: line.text.utf8)
                    reconstructedOld.append(10)
                }
            case .insert(let start, let count):
                changed = true
                for line in core.newLines[start..<(start + count)] {
                    reconstructedNew.append(contentsOf: line.text.utf8)
                    reconstructedNew.append(10)
                }
            }
        }
        XCTAssertTrue(changed)
        XCTAssertEqual(reconstructedOld, Data(old.utf8))
        XCTAssertEqual(reconstructedNew, Data(new.utf8))
        XCTAssertEqual(core.oldLines[1].utf16Range, NSRange(location: 7, length: 12))
        XCTAssertEqual(core.newLines[1].utf16Range, NSRange(location: 7, length: 13))
        let identical = DiffCore.compute(oldText: new, newText: new)
        XCTAssertEqual(identical.ops, [.equal(oldStart: 0, newStart: 0, count: 3)])
    }

    func testCanonicalEquivalentTokensHaveExactUTF16Emphasis() throws {
        let result = try XCTUnwrap(DiffIntraline.diff(old: "let café = 1", new: "let cafe\u{301} = 1"))
        XCTAssertEqual(result.oldRanges, [NSRange(location: 4, length: 4)])
        XCTAssertEqual(result.newRanges, [NSRange(location: 4, length: 5)])
        XCTAssertNil(DiffIntraline.diff(old: "中文👋", new: "中文👋"))
    }
}


/// Fixtures occasionally need every representation to compare independent
/// consumers. Production only prepares the editor or readonly documents.
extension DiffComputation {
    nonisolated struct Fixture {
        let review: DiffComputation
        let editState: DiffEditState
        var unified: DiffSideDocument { review.unified }
        var splitLeft: DiffSideDocument { review.splitLeft }
        var splitRight: DiffSideDocument { review.splitRight }
    }

    nonisolated static func build(core: DiffCore, revealedLines: [Range<Int>]?) -> Fixture {
        .init(review: review(core: core, revealedLines: revealedLines),
              editState: editing(core: core, revealedLines: revealedLines, split: false).state)
    }

    nonisolated static func compute(oldText: String, newText: String) -> Fixture {
        build(core: .compute(oldText: oldText, newText: newText), revealedLines: nil)
    }
}

extension DiffEditFold {
    nonisolated static func sourceFolds(in document: DiffSideDocument, lineCount: Int) -> [Self] {
        let rows = document.rows
        var following = Array(repeating: lineCount + 1, count: rows.count)
        var next = lineCount + 1
        for index in rows.indices.reversed() {
            following[index] = next
            if let line = rows[index].newLine { next = line }
        }
        var previous = 0
        var result: [Self] = []
        for (index, row) in rows.enumerated() {
            if let separator = row.collapsed {
                let end = min(lineCount, following[index] - 1)
                if end > previous, end - previous == separator.hiddenLines {
                    result.append(Self(range: previous..<end, separator: separator))
                }
            } else if let line = row.newLine {
                previous = line
            }
        }
        return result
    }
}

extension DiffDisplay {
    /// Tests that need both layouts can project the accepted core even when its
    /// native presentation only uses a raw editor or a normalized Unified.
    @MainActor var computation: DiffComputation {
        review?.layouts ?? .review(core: core, revealedLines: [])
    }
}

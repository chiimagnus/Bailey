import AppKit
import XCTest
@testable import Bailey

@MainActor
final class DiffFoldLiveMutationTests: XCTestCase {
    func testLiveGitRowsKeepLFIdentityAcrossNativeSeparatorTransitions() throws {
        for initial in ["zero\none\ntwo\n", "zero\r\none\r\ntwo"] {
            let view = DiffTextView()
            view.string = initial
            view.resetLiveGitLineIndex()
            let storage = try XCTUnwrap(view.textStorage)
            func verify() {
                let expected = NativeTextLineIndex(gitLF: storage.string)
                let count = storage.length == 0 ? 0
                    : expected.lineCount - (storage.mutableString.character(at: storage.length - 1) == 10 ? 1 : 0)
                XCTAssertEqual(view.liveGitSourceLineCount, count)
                for row in 0..<expected.lineCount {
                    XCTAssertEqual(view.liveGitOffset(forLine: row), expected.offset(atLine: row))
                }
                XCTAssertNil(view.liveGitOffset(forLine: expected.lineCount))
                for offset in 0...storage.length {
                    XCTAssertEqual(view.liveGitLine(atUTF16: offset), expected.row(at: offset))
                }
            }
            func edit(_ range: NSRange, _ text: String) throws {
                storage.replaceCharacters(in: range, with: text)
                XCTAssertNotNil(view.adjustLiveFoldSource(in: range, replacement: text))
                verify()
            }
            verify()
            for separator in ["\r", "\u{0085}", "\u{2028}", "\u{2029}"] {
                let offset = 2
                try edit(NSRange(location: offset, length: 0), separator)
                try edit(NSRange(location: offset + 1, length: 0), "\n")
                try edit(NSRange(location: offset + 1, length: 1), "")
                try edit(NSRange(location: offset, length: separator.utf16.count), "")
                XCTAssertEqual(storage.string, initial)
            }
            if initial.contains("\r\n") {
                let lf = (initial as NSString).range(of: "\r\n").location + 1
                try edit(NSRange(location: lf, length: 1), "")
                try edit(NSRange(location: lf, length: 0), "\n")
                XCTAssertEqual(storage.string, initial)
            }
            view.retireNativeDocument()
        }
    }

    func testSparseDecorationIndexesMatchEveryLiveRowMutation() {
        let fold = DiffCollapsedRun(baselineRange: 4..<28, direction: .both)
        let kinds: [DiffRowKind] = [.added, .added, .context, .removed, .collapsed,
                                    .filler, .context, .added, .removed, .removed]
        func verify(_ projection: DiffDecorations, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(projection.addedRows, IndexSet(projection.rows.indices.filter {
                projection.rows[$0].kind == .added
            }), file: file, line: line)
            XCTAssertEqual(projection.removedRows, IndexSet(projection.rows.indices.filter {
                projection.rows[$0].kind == .removed
            }), file: file, line: line)
            XCTAssertEqual(projection.collapsedRows, IndexSet(projection.rows.indices.filter {
                projection.rows[$0].collapsed != nil
            }), file: file, line: line)
            XCTAssertEqual(projection.maxNewLine, projection.rows.count, file: file, line: line)
        }
        for lower in 0...kinds.count {
            for upper in lower...kinds.count {
                for inserted in [0, 1, 3, 12] {
                    let rows = kinds.enumerated().map { index, kind in
                        DiffDecorations.Row(kind: kind, oldLine: nil, newLine: index + 1,
                                            emphasis: [], missingNewline: false,
                                            collapsed: kind == .collapsed ? fold : nil)
                    }
                    var projection = DiffDecorations(rows: rows, lineStartOffsets: [],
                                                     maxOldLine: 0, maxNewLine: rows.count)
                    verify(projection)
                    projection.replaceEditRows(lower..<upper, with: inserted)
                    verify(projection)
                    if !projection.rows.isEmpty {
                        let target = min(lower, projection.rows.count - 1)
                        projection.setCollapsed(fold, at: target)
                        verify(projection)
                        projection.setCollapsed(nil, at: target)
                        verify(projection)
                    }
                }
            }
        }
    }

    func testReplacingHiddenSourceKeepsUnrelatedContextCollapsedDuringDebounce() throws {
        let text = (0..<32).map { "line \($0)\n" }.joined()
        for replacement in ["edited 14", "edited\n14"] {
            let editor = DiffTextView()
            editor.string = text
            let index = NativeTextLineIndex(text as NSString, breakMode: .gitLF)
            let starts = (0..<index.lineCount).map(index.offset(atLine:))
            let originalFold = DiffEditFold(
                range: 5..<23,
                separator: DiffCollapsedRun(baselineRange: 5..<23, direction: .both)
            )
            editor.resetLiveGitLineIndex()
            XCTAssertTrue(editor.setEditingFolds([originalFold]))
            let range = (text as NSString).range(of: "line 14")
            XCTAssertNotEqual(range.location, NSNotFound)

            editor.textStorage?.replaceCharacters(in: range, with: replacement)
            let edited = try XCTUnwrap(editor.adjustLiveFoldSource(
                in: range, replacement: replacement
            ))
            XCTAssertEqual(edited.lineDelta, replacement.contains("\n") ? 1 : 0)
            XCTAssertTrue(editor.editingFolds.contains { $0.range.contains(8) },
                          "Editing line 14 must not reveal unrelated hidden line 8")
            let shiftedRow = 20 + edited.lineDelta
            XCTAssertTrue(editor.editingFolds.contains { $0.range.contains(shiftedRow) },
                          "Editing line 14 must not reveal unrelated hidden line 20")
        }
    }

    func testRemovedRowGhostStaysOnItsSourceLineDuringLiveNewlineEdit() throws {
        let before = (0..<80).map { "line \($0)\n" }.joined()
        let after = before.replacingOccurrences(of: "line 40\n", with: "changed 40\n")
        let core = DiffCore.compute(oldText: before, newText: after)
        let projection = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: projection.unified,
                                             lineCount: core.newLines.count)
        let starts = core.newLines.map(\.utf16Range.location)
        let ghost = try XCTUnwrap(projection.editState.ghosts.first)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        pane.setEditBufferText(after)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(
                state: projection.editState,
                lineCount: starts.count,
                ghostBlocks: [
                    .init(anchorLine: ghost.anchorLine, firstOldLine: ghost.firstOldLine,
                          lines: [NSAttributedString(string: "line 40")])
                ]
            ),
            revision: 1
        )
        XCTAssertNotNil(pane.decorations.ghostsByAnchor[ghost.anchorLine])
        let insertion = NSRange(location: (after as NSString).range(of: "line 10").location,
                                length: 0)
        pane.textView.textStorage?.replaceCharacters(in: insertion, with: "\n")
        pane.applyLiveNativeEdit(previousRange: insertion, replacement: "\n")
        let newAnchor = ghost.anchorLine + 1
        XCTAssertNotNil(pane.decorations.ghostsByAnchor[newAnchor],
                        "A deleted row must follow its source line without waiting for Diff")
        XCTAssertNil(pane.decorations.ghostsByAnchor[ghost.anchorLine])
        XCTAssertEqual(pane.textView.liveGitOffset(forLine: newAnchor),
                       (pane.textView.string as NSString).range(of: "changed 40").location)
        XCTAssertEqual(pane.decorations.rows.count, starts.count + 1)
    }

    func testUnifiedDeletedAndNativeGlyphsShareHorizontalOrigin() throws {
        for (appearance, size, padding) in [
            (NSAppearance.Name.aqua, CGFloat(13), CGFloat(5)),
            (.darkAqua, 19, 11),
        ] {
            let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
            let window = NSWindow(contentRect: CGRect(x: -900, y: -900, width: 440, height: 240),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: appearance)
            window.contentView = pane
            window.orderFront(nil)
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let style = DiffTypography.paragraphStyle(for: font)
            let ink = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
            let source = "MMMM live\n    MMMM live\n" + String(repeating: "wide ", count: 70) + "\n"
            pane.applyTypography(font: font, paragraphStyle: style, textColor: ink)
            pane.setEditBufferText(source)
            pane.textView.textContainer?.lineFragmentPadding = padding
            let ghost = DiffDecorations.GhostBlock(anchorLine: 0, firstOldLine: 1, lines:
                ["MMMM deleted", "    MMMM deleted"].map {
                    NSAttributedString(string: $0, attributes: [
                        .font: font, .paragraphStyle: style, .foregroundColor: ink,
                    ])
                })
            pane.setEditingFolds([], baseDecorations: .edit(
                state: .init(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: 3, ghostBlocks: [ghost]
            ), revision: 1)
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let height = DiffTypography.lineHeight(for: font)
            let sourceRows = DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations
            )
            let firstBody = try XCTUnwrap(sourceRows.first { $0.index == 0 && !$0.isContinuation })
            let indentedBody = try XCTUnwrap(sourceRows.first { $0.index == 1 && !$0.isContinuation })

            func compareInk(at scrollX: CGFloat, includeUnindented: Bool) throws -> Int {
                pane.setScrollOffset(CGPoint(x: scrollX, y: 0))
                pane.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                    .retagging(with: .sRGB))
                pane.cacheDisplay(in: pane.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / pane.bounds.width
                func leftInk(in rowY: CGFloat) throws -> Int {
                    let x0 = Int(pane.scrollView.frame.minX * scale)
                    let x1 = min(bitmap.pixelsWide, x0 + Int(130 * scale))
                    let y0 = max(0, Int((rowY + 1) * scale))
                    let y1 = min(bitmap.pixelsHigh, Int((rowY + height - 1) * scale))
                    return try XCTUnwrap((x0..<x1).first { x in
                        (y0..<y1).contains { y in
                            guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
                            else { return false }
                            return pixel.redComponent > 0.7 && pixel.blueComponent > 0.7
                                && pixel.greenComponent < 0.4
                        }
                    }, "No actual glyph ink at y=\(rowY), scroll x=\(scrollX)")
                }
                if includeUnindented {
                    XCTAssertEqual(Double(try leftInk(in: 0)), Double(try leftInk(in: firstBody.frame.minY)),
                                   accuracy: 1, "Virtual and native ink must have the same x without indentation")
                }
                let deletedX = try leftInk(in: height)
                XCTAssertEqual(Double(deletedX), Double(try leftInk(in: indentedBody.frame.minY)),
                               accuracy: 1, "The same four leading spaces must keep the same x after scrolling")
                if includeUnindented {
                    let unindentedX = try leftInk(in: 0)
                    XCTAssertGreaterThan(Double(deletedX - unindentedX), 20 * scale)
                }
                return deletedX
            }

            let before = try compareInk(at: 0, includeUnindented: true)
            let after = try compareInk(at: 17, includeUnindented: false)
            XCTAssertGreaterThan(pane.scrollView.contentView.bounds.minX, 10)
            XCTAssertLessThan(after, before)
            XCTAssertEqual(pane.textView.string, source)
        }
    }

    func testLeadingDeletionGhostNeverOverlapsEditableGlyphsAfterNewlineEdit() throws {
        let original = "let value = 2\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -900, y: -900, width: 700, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(original)
        let initialOffsets = [0]
        let ghost = DiffDecorations.GhostBlock(
            anchorLine: 0, firstOldLine: 1,
            lines: [NSAttributedString(string: "let value = 1")]
        )
        let state = DiffEditState(addedLines: [0], addedEmphasis: [:], ghosts: [])
        pane.setEditingFolds([],
                             baseDecorations: .edit(state: state,
                                                    lineCount: 1, ghostBlocks: [ghost]),
                             revision: 1)
        pane.layoutSubtreeIfNeeded()

        func assertNoOverlap(_ phase: String) {
            let first = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                     decorations: pane.decorations)
                .first { $0.index == 0 && !$0.isContinuation }
            let row = try? XCTUnwrap(first)
            let lineHeight = DiffTypography.lineHeight(for: pane.textView.font
                ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))
            XCTAssertGreaterThanOrEqual(row?.frame.minY ?? -1, lineHeight - 1,
                                        "\(phase): source glyphs must start below the deleted row")
            let screenRect = pane.textView.firstRect(
                forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil
            )
            let nativeRect = pane.textView.convert(window.convertFromScreen(screenRect), from: nil)
            XCTAssertGreaterThanOrEqual(nativeRect.minY, lineHeight - 1,
                                        "\(phase): actual TextKit glyph must stay outside the removed ghost")
        }

        assertNoOverlap("initial")
        let insertion = NSRange(location: original.utf16.count, length: 0)
        pane.textView.textStorage?.replaceCharacters(
            in: insertion, with: "let value = 3 // 中文 👋\n")
        pane.applyLiveNativeEdit(previousRange: insertion,
                                 replacement: "let value = 3 // 中文 👋\n")
        pane.layoutSubtreeIfNeeded()
        XCTAssertNotNil(pane.decorations.ghostsByAnchor[0],
                        "An append must not lose an unrelated deletion at the start")
        XCTAssertEqual(pane.textView.textContainerInset.height,
                       DiffTypography.lineHeight(for: font), accuracy: 1,
                       "An unchanged leading ghost still reserves its native top inset")
        assertNoOverlap("after append")
        XCTAssertEqual(pane.textView.string,
                       original + "let value = 3 // 中文 👋\n")
        let larger = NSFont.monospacedSystemFont(ofSize: 19, weight: .regular)
        pane.applyTypography(font: larger,
                             paragraphStyle: DiffTypography.paragraphStyle(for: larger),
                             textColor: .textColor)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.textContainerInset.height,
                       DiffTypography.lineHeight(for: larger), accuracy: 1,
                       "Font changes must resize the ghost's actual native text gap")
        assertNoOverlap("after font change")
        pane.decorations = .empty
        XCTAssertEqual(pane.textView.textContainerInset.height, 0, accuracy: 0.5,
                       "Removing the last leading deletion must remove its top inset")
    }

    func testLineBoundaryInsertAndDeleteDoNotAttachOldColorsToWrongSourceRows() {
        let text = "row 0\nrow 1\nrow 2\nrow 3\n"
        for (line, deletedRows, replacement, expectedColoredLine) in [
            (2, 0, "\n", 3),
            (1, 2, "", 1),
        ] {
            let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
            pane.setEditBufferText(text)
            let index = NativeTextLineIndex(text as NSString, breakMode: .gitLF)
            let starts = (0..<index.lineCount).map(index.offset(atLine:))
            pane.setEditingFolds(
                [],
                baseDecorations: .edit(
                    state: DiffEditState(addedLines: [deletedRows == 0 ? 2 : 3],
                                         addedEmphasis: [:], ghosts: []),
                    lineCount: starts.count, ghostBlocks: []
                ),
                revision: 1
            )
            let start = starts[line]
            let length = starts[line + deletedRows] - start
            let range = NSRange(location: start, length: length)
            pane.textView.textStorage?.replaceCharacters(in: range, with: replacement)
            pane.applyLiveNativeEdit(previousRange: range, replacement: replacement)
            XCTAssertEqual(pane.decorations.rows[expectedColoredLine].kind, .added,
                           "Unedited original content must retain its row tint after structural edit")
            if deletedRows == 0 {
                XCTAssertEqual(pane.decorations.rows[line].kind, .context,
                               "Inserted empty line must not borrow the original highlighted row tint")
            }
        }
    }

    func testFoldedTextKitEnumeratesOnlyVisibleSourceInBothDirections() throws {
        let source = (0..<100).map { "row \($0)" }.joined(separator: "\n")
        let starts = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let collapsed = [10..<45, 60..<94]
        let folds = collapsed.map {
            DiffEditFold(range: $0,
                         separator: DiffCollapsedRun(baselineRange: $0, direction: .both))
        }
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            folds, baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: starts.count, ghostBlocks: []),
            revision: 1
        )
        let content = pane.textView.nativeContentManager
        let base = content.documentRange.location
        let wanted = (0..<100).filter { row in
            !collapsed.contains { $0.contains(row) && $0.lowerBound != row }
        }
        for reverse in [false, true] {
            var actual: [Int] = []
            let edge = content.enumerateTextElements(
                from: nil, options: reverse ? .reverse : []
            ) { element in
                if let range = element.elementRange {
                    let offset = content.offset(from: base, to: range.location)
                    actual.append(pane.textView.liveGitLine(atUTF16: offset) ?? -1)
                }
                return true
            }
            XCTAssertEqual(actual, reverse ? Array(wanted.reversed()) : wanted)
            XCTAssertEqual(content.offset(from: base, to: try XCTUnwrap(edge)),
                           reverse ? 0 : (source as NSString).length)
        }
        let hiddenOffset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: 30))
        let hiddenLocation = try XCTUnwrap(content.location(base, offsetBy: hiddenOffset))
        for (reverse, nextExpected) in [(false, 45), (true, 10)] {
            var first: Int?
            _ = content.enumerateTextElements(
                from: hiddenLocation, options: reverse ? .reverse : []
            ) { element in
                guard let range = element.elementRange else { return true }
                let offset = content.offset(from: base, to: range.location)
                first = pane.textView.liveGitLine(atUTF16: offset)
                return false
            }
            XCTAssertEqual(first, nextExpected,
                           "Enumeration starting inside hidden text must reach a visible row")
        }
    }

    func testNewSourceRetiresOldFoldsGhostsAndPresentationRevision() {
        let oldText = (0..<200).map { "old \($0)" }.joined(separator: "\n")
        let oldStarts = DiffLineSplitter.lines(of: oldText).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        pane.setEditBufferText(oldText)
        let range = 50..<150
        pane.setEditingFolds(
            [DiffEditFold(range: range,
                          separator: DiffCollapsedRun(baselineRange: range, direction: .both))],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: oldStarts.count,
                ghostBlocks: [.init(anchorLine: 175, firstOldLine: 175,
                                    lines: [NSAttributedString(string: "old deletion")])]),
            revision: 1
        )
        XCTAssertFalse(pane.textView.editingFolds.isEmpty)
        XCTAssertNotNil(pane.decorations.ghostsByAnchor[175])

        let replacement = "fresh\ncontent\n"
        pane.setEditBufferText(replacement)
        XCTAssertEqual(pane.textView.string, replacement)
        XCTAssertTrue(pane.textView.editingFolds.isEmpty)
        XCTAssertTrue(pane.decorations.rows.isEmpty)
        XCTAssertTrue(pane.decorations.ghostsByAnchor.isEmpty)
        XCTAssertNil(pane.textView.overrideContentHeight)

        let newStarts = DiffLineSplitter.lines(of: replacement).lines.map(\.utf16Range.location)
        pane.setEditingFolds(
            [], baseDecorations: .edit(
                state: DiffEditState(addedLines: [1], addedEmphasis: [:], ghosts: []),
                lineCount: newStarts.count, ghostBlocks: []),
            revision: 1
        )
        XCTAssertEqual(pane.decorations.rows.count, 2,
                       "A new source must accept its first presentation despite reused version")
        XCTAssertEqual(pane.decorations.rows[1].kind, .added)
        XCTAssertEqual(pane.textView.liveGitOffset(forLine: 1), 6)
    }

    func testLiveGhostVirtualRowsDoNotRewriteParagraphSpacingAcrossCRChanges() throws {
        let text = "first\nsecond\n"
        let second = (text as NSString).range(of: "second").location
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(text)
        pane.setEditingFolds(
            [], baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: 2,
                ghostBlocks: [.init(anchorLine: 1, firstOldLine: 1,
                                    lines: [NSAttributedString(string: "removed")])]),
            revision: 1
        )
        pane.textView.isEditable = true
        pane.textView.onCharacterEdit = { [weak pane] range, replacement, _ in
            pane?.applyLiveNativeEdit(previousRange: range, replacement: replacement)
        }
        func ghostGap() throws -> CGFloat {
            let attributes = try XCTUnwrap(pane.textView.textStorage)
            let style = attributes.attribute(.paragraphStyle, at: second,
                                             effectiveRange: nil) as? NSParagraphStyle
            return style?.paragraphSpacingBefore ?? 0
        }
        XCTAssertEqual(try ghostGap(), 0, accuracy: 0.5,
                       "Fixed LF uses virtual deletion geometry, not native paragraph spacing")
        pane.textView.insertText("\r", replacementRange: NSRange(location: second + 3, length: 0))
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)
        XCTAssertEqual(try ghostGap(), 0, accuracy: 0.5,
                       "CR must retain virtual ghost geometry without rewriting source paragraphs")
        pane.textView.insertText("", replacementRange: NSRange(location: second + 3, length: 1))
        XCTAssertFalse(pane.textView.hasNativeNonLFSeparators)
        XCTAssertEqual(try ghostGap(), 0, accuracy: 0.5,
                       "Restoring LF-only text must remove stale native ghost spacing")
        XCTAssertEqual(pane.textView.string, text)
        XCTAssertEqual(pane.textView.liveGitSourceLineCount, 2)
    }

    func testEmphasisKeepsItsSourceCharacterAcrossAnEarlierStructuralEdit() {
        let source = "first\nabcXdef\nthird\n"
        let starts = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            [], baseDecorations: .edit(
                state: DiffEditState(addedLines: [1],
                                     addedEmphasis: [1: [NSRange(location: 3, length: 1)]],
                                     ghosts: []),
                lineCount: starts.count, ghostBlocks: []),
            revision: 1
        )
        XCTAssertEqual(pane.decorations.rows[1].emphasis,
                       [NSRange(location: 3, length: 1)])
        pane.textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0),
                                                     with: "inserted\n")
        pane.applyLiveNativeEdit(previousRange: NSRange(location: 0, length: 0),
                                 replacement: "inserted\n")
        XCTAssertEqual(pane.decorations.rows[2].kind, .added)
        XCTAssertEqual(pane.decorations.rows[2].emphasis,
                       [NSRange(location: 3, length: 1)])
        let offset = pane.textView.liveGitOffset(forLine: 2) ?? -1
        XCTAssertEqual((pane.textView.string as NSString).substring(
            with: NSRange(location: offset + 3, length: 1)), "X")
    }

    func testLiveGitRowsExcludeTerminalEmptyParagraphAcrossEOFEdits() {
        let cases: [(text: String, range: NSRange, replacement: String)] = [
            ("first\nsecond\n", NSRange(location: 0, length: 0), "\n"),
            ("one\n", NSRange(location: 4, length: 0), "tail"),
            ("one\n", NSRange(location: 4, length: 0), "tail\n"),
            ("one", NSRange(location: 3, length: 0), "\n"),
            ("one\n", NSRange(location: 3, length: 1), ""),
            ("one\n", NSRange(location: 0, length: 4), ""),
            ("", NSRange(location: 0, length: 0), "one\n"),
            ("one\n", NSRange(location: 4, length: 0), "\n"),
        ]
        for item in cases {
            let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
            pane.setEditBufferText(item.text)
            let originalLines = DiffLineSplitter.lines(of: item.text).lines
            let starts = originalLines.map(\.utf16Range.location)
            pane.setEditingFolds(
                [], baseDecorations: .edit(
                    state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                    lineCount: starts.count, ghostBlocks: []),
                revision: 1
            )
            let changed = (item.text as NSString).replacingCharacters(in: item.range,
                                                                       with: item.replacement)
            pane.textView.textStorage?.replaceCharacters(in: item.range, with: item.replacement)
            pane.applyLiveNativeEdit(previousRange: item.range, replacement: item.replacement)
            let actualLines = DiffLineSplitter.lines(of: changed).lines
            XCTAssertEqual(pane.textView.liveGitSourceLineCount, actualLines.count,
                           "Git source line count must exclude TextKit's terminal empty paragraph")
            XCTAssertEqual(pane.decorations.rows.count, max(1, actualLines.count),
                           "Live Diff rows must track Git line count after EOF changes")
            XCTAssertEqual(pane.textView.string, changed)
        }
    }

    func testUnfoldedEditableDiffRowsTrackInsertedLFBeforeBackgroundProjection() {
        let text = "first\nsecond\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        pane.setEditBufferText(text)
        let starts = DiffLineSplitter.lines(of: text).lines.map(\.utf16Range.location)
        let state = DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: [])
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(state: state,
                                   lineCount: starts.count, ghostBlocks: []),
            revision: 1
        )
        let insertion = NSRange(location: "first".utf16.count, length: 0)
        pane.textView.textStorage?.replaceCharacters(in: insertion, with: "\n")
        pane.applyLiveNativeEdit(previousRange: insertion, replacement: "\n")
        XCTAssertEqual(pane.decorations.rows.count, starts.count + 1,
                       "An unfolded editable Diff must not display stale row numbers during debounce")
        XCTAssertEqual(pane.textView.liveGitSourceLineCount, starts.count + 1)
        XCTAssertEqual(pane.decorations.rows.count, starts.count + 1)
    }
}

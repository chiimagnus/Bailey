import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import Bailey

private final class NativeParagraphCounter: NSObject, NSTextContentStorageDelegate {
    var requested = 0

    func textContentStorage(_ storage: NSTextContentStorage,
                            textParagraphWith range: NSRange) -> NSTextParagraph? {
        requested += 1
        return nil
    }
}

@MainActor
final class NativeEditorLayoutTests: XCTestCase {
    func testColorFollowsParagraphOwnershipThroughNativeMarkedInputAndUndo() throws {
        let prefix = "kept\r\n"
        let limit = SourceContentStorage.paragraphLimit
        let original = prefix + "func " + String(repeating: "x", count: limit - 7) + "\n"
        let start = prefix.utf16.count
        let token = NSRange(location: start, length: 4)
        let coverage = IndexSet(integersIn: start..<(start + 4))
        let buffer = NSTextStorage(string: original)
        let source = SourceContentStorage()
        source.install(buffer, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: source)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 660, height: 250),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor
        defer { window.contentView = nil; window.close(); editor.retireNativeDocument() }

        editor.setSourceBaseForeground(.textColor)
        editor.updateSyntaxForeground([SyntaxForegroundRun(range: token, color: .systemRed)], in: coverage)
        XCTAssertEqual(buffer.attribute(.foregroundColor, at: start, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertTrue(SyntaxForegroundRun.installed(in: coverage, on: editor.nativeLayoutManager).isEmpty)

        var accepted: [(range: NSRange, replacement: String)] = []
        editor.onCharacterEdit = { accepted.append(($0, $1)); _ = $2 }
        let position = buffer.length - 1
        editor.setSelectedRange(NSRange(location: position, length: 0))
        editor.setMarkedText("拼音", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: .notFound)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(source.paragraphs.map(\.start), [start])
        XCTAssertNotEqual(buffer.attribute(.foregroundColor, at: start, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertNotEqual(buffer.attribute(.foregroundColor, at: position, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertEqual(accepted.last?.range, NSRange(location: position, length: 0))
        XCTAssertEqual(accepted.last?.replacement, "拼音")

        editor.updateSyntaxForeground([SyntaxForegroundRun(range: token, color: .systemGreen)], in: coverage)
        XCTAssertEqual(SyntaxForegroundRun.installed(in: coverage, on: editor.nativeLayoutManager).first?.color,
                       .systemGreen)
        editor.insertText("中", replacementRange: .notFound)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertTrue(source.paragraphs.isEmpty)
        XCTAssertTrue(SyntaxForegroundRun.installed(in: coverage, on: editor.nativeLayoutManager).isEmpty)
        XCTAssertEqual(buffer.string, String(original.dropLast()) + "中\n")
        XCTAssertEqual(accepted.last?.range, NSRange(location: position, length: 2))
        XCTAssertEqual(accepted.last?.replacement, "中")
        editor.undoManager?.undo()
        XCTAssertEqual(Data(buffer.string.utf8), Data(original.utf8))
    }

    func testProjectedTailRetiresOldNativeForegroundWhenDeletionMovesItIntoOrdinaryText() throws {
        let prefix = String(repeating: "x", count: SourceContentStorage.paragraphLimit + 1)
        let suffix = "func smallTail() {}"
        let buffer = NSTextStorage(string: prefix + suffix)
        let source = SourceContentStorage()
        source.install(buffer, paragraphs: SourceContentStorage.longParagraphs(in: buffer.mutableString,
                       from: 0, to: buffer.length))
        source.wrapsLongParagraphs = true
        let editor = NativeCodeTextView(contentStorage: source)
        defer { editor.retireNativeDocument() }
        editor.setSourceBaseForeground(.textColor)
        let start = prefix.utf16.count
        let oldToken = start..<(start + 4)
        let layout = editor.nativeLayoutManager
        editor.updateSyntaxForeground([.init(range: NSRange(oldToken), color: .systemRed)],
                                      in: IndexSet(integersIn: oldToken))
        XCTAssertEqual(SyntaxForegroundRun.installed(in: IndexSet(integersIn: oldToken), on: layout).first?.color,
                       .systemRed)
        let native = try XCTUnwrap(NSTextRange(NSRange(oldToken), in: source))
        layout.addRenderingAttribute(.backgroundColor, value: NSColor.systemOrange, for: native)

        buffer.replaceCharacters(in: NSRange(location: 0, length: start), with: "")
        let coverage = IndexSet(integersIn: 0..<4)
        XCTAssertEqual(buffer.string, suffix)
        XCTAssertTrue(source.paragraphs.isEmpty)
        XCTAssertTrue(SyntaxForegroundRun.installed(in: coverage, on: layout).isEmpty)
        var background: NSColor?
        layout.enumerateRenderingAttributes(from: source.documentRange.location, reverse: false) { _, attributes, _ in
            background = attributes[.backgroundColor] as? NSColor
            return false
        }
        XCTAssertEqual(background, .systemOrange)
        editor.updateSyntaxForeground([.init(range: NSRange(0..<4), color: .systemGreen)], in: coverage)
        XCTAssertEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemGreen)
        XCTAssertTrue(SyntaxForegroundRun.installed(in: coverage, on: layout).isEmpty)
    }

    func testSourceForegroundPreservesOtherAttributesAcrossPaletteRenameAndDiskReload() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).swift")
        try Data("func f() {}\n".utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(file: file, font: TerminalFont.editor(),
            palette: .theme(dark: false), wrapLines: false, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); file.retireContent() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
        let buffer = file.nativeTextStorage
        let token = NSRange(location: 0, length: 4)
        let coverage = IndexSet(integersIn: 0..<4)
        let base = try XCTUnwrap(editor.textColor)
        buffer.addAttribute(.backgroundColor, value: NSColor.systemBrown, range: token)
        editor.updateSyntaxForeground([SyntaxForegroundRun(range: token, color: .systemRed)], in: coverage)
        editor.setSourceBaseForeground(base)
        XCTAssertEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertEqual(buffer.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemBrown)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)

        editor.setSourceBaseForeground(.systemBlue)
        XCTAssertEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemBlue)
        editor.updateSyntaxForeground([SyntaxForegroundRun(range: token, color: .systemRed)], in: coverage)
        editor.updateSyntaxHighlighting(for: "renamed.txt")
        XCTAssertEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemBlue)
        XCTAssertEqual(buffer.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemBrown)

        editor.insertText("中文", replacementRange: NSRange(location: 5, length: 1))
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data("func 中文() {}\n".utf8))
        let disk = Data("struct External { }\r\n".utf8)
        try disk.write(to: path, options: .atomic)
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(Data(file.text.utf8), disk)
        XCTAssertFalse(file.nativeTextStorage === buffer)
        XCTAssertTrue(buffer.string.isEmpty)
        XCTAssertFalse(file.isDirty)
    }

    func testSourceForegroundDoesNotMaterializeSingle32MiBParagraphOnBoundaryEdit() throws {
        let bytes = 32 * 1024 * 1024
        let original = "func curr() {}\n" + String(repeating: "x", count: bytes - 15)
        XCTAssertEqual(original.utf8.count, bytes)
        let buffer = NSTextStorage(string: original)
        let source = SourceContentStorage()
        source.install(buffer, paragraphs: SourceContentStorage.longParagraphs(in: buffer.mutableString,
                       from: 0, to: buffer.length), index: SourceContentStorage.InitialIndex(buffer.mutableString))
        source.wrapsLongParagraphs = true
        let editor = NativeCodeTextView(contentStorage: source)
        defer { editor.retireNativeDocument() }
        editor.setSourceBaseForeground(.textColor)
        let token = NSRange(location: 0, length: 4)
        let coverage = IndexSet(integersIn: 0..<4)
        let separator = (original as NSString).range(of: "\n")
        let longStart = try XCTUnwrap(source.location(source.documentRange.location,
                                                     offsetBy: NSMaxRange(separator)))
        func firstTailPiece() -> NSTextElement? {
            var cached: NSTextElement?
            _ = source.enumerateTextElements(from: longStart, options: []) { cached = $0; return false }
            return cached
        }
        let piece = try XCTUnwrap(firstTailPiece())
        editor.updateSyntaxForeground([SyntaxForegroundRun(range: token, color: .systemRed)], in: coverage)
        XCTAssertEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertTrue(firstTailPiece() === piece, "An ordinary token must not evict the unrelated giant paragraph piece")
        var before = rusage(), after = rusage()
        getrusage(RUSAGE_SELF, &before)
        let started = ContinuousClock.now
        buffer.replaceCharacters(in: separator, with: "")
        let elapsed = started.duration(to: .now)
        getrusage(RUSAGE_SELF, &after)
        XCTAssertEqual(source.paragraphs, [.init(start: 0, bodyEnd: bytes - 1, end: bytes - 1)])
        XCTAssertNotEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemRed)
        var sizes: [Int] = []
        _ = source.enumerateTextElements(from: nil, options: []) {
            sizes.append(($0 as? NSTextParagraph)?.attributedString.length ?? 0)
            return sizes.count < 2
        }
        XCTAssertEqual(sizes, [8192, 8192])
        editor.updateSyntaxForeground([SyntaxForegroundRun(range: token, color: .systemGreen)], in: coverage)
        XCTAssertEqual(SyntaxForegroundRun.installed(in: coverage, on: editor.nativeLayoutManager).first?.color,
                       .systemGreen)
        XCTAssertNotEqual(buffer.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemGreen)
        XCTAssertEqual(buffer.length, bytes - 1)
        XCTAssertEqual(buffer.mutableString.character(at: bytes - 2), 120)
        print("Single32MiB projection join: \(elapsed), high-water delta \(after.ru_maxrss - before.ru_maxrss) B")
    }
    func testLargeCSVSourceKeepsLayoutElementsBoundedWithoutChangingTheDocument() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).csv")
        let body = "kind,value\r\nsingle,\"" + String(repeating: "0123456789abcdef", count: 20_000) + "\"\r\n"
        try Data(body.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(file: file, font: TerminalFont.editor(),
            palette: .theme(dark: false), wrapLines: false, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 740, height: 450),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); file.retireContent() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
        XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
        XCTAssertTrue(editor.string.utf8.elementsEqual(body.utf8))
        var lengths = [Int]()
        _ = editor.nativeContentManager.enumerateTextElements(from: nil, options: []) { element in
            if let paragraph = element as? NSTextParagraph { lengths.append(paragraph.attributedString.length) }
            return true
        }
        XCTAssertFalse(lengths.isEmpty)
        XCTAssertLessThan(try XCTUnwrap(lengths.max()), 65_536, "One native layout unit must not encompass the entire value")
        XCTAssertEqual(editor.lineNumber(atUTF16Offset: (body as NSString).length), 3)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(body.utf8))
    }

    func testInitialSourceGeometryTracksFormFeedWithoutSplittingLines() {
        for offset in [0, 15, 16, 255, 256, 4095, 4096, 65536] {
            let prefix = String(repeating: "a", count: offset)
            for suffix in ["", "👋\r\n文", "\r\u{000C}\n", "\u{2028}\u{2029}"] {
                let source = (prefix + "\u{000C}" + suffix) as NSString
                let geometry = SourceContentStorage.initialGeometry(in: source)
                XCTAssertTrue(geometry.index.hasFormFeed)
                XCTAssertEqual(geometry.index.lines.row(at: offset + 1), 0)
                XCTAssertEqual(geometry.index.lines.length, source.length)
                XCTAssertEqual(geometry.paragraphs, SourceContentStorage.longParagraphs(
                    in: source, from: 0, to: source.length))
            }
        }
        XCTAssertFalse(SourceContentStorage.InitialIndex("\r\n\u{000B}\u{0085}\u{2028}\u{2029}").hasFormFeed)
    }

    func testInitialSourceGeometrySharesExactOversizedFoundationParagraphs() {
        let limit = SourceContentStorage.paragraphLimit
        let separateNativeLines = String(repeating: "x", count: 32_766) + "\u{0085}"
            + String(repeating: "文", count: 32_767) + "\u{2028}👋abc"
        let boundaries = String(repeating: "y", count: 4_095) + "\r\n前\u{000C}\u{2029}"
        for end in ["", "\r", "\n", "\r\n", "\u{2029}", "\u{2028}", "\u{0085}"] {
            let source = (boundaries + separateNativeLines + end) as NSString
            let geometry = SourceContentStorage.initialGeometry(in: source)
            let expected = SourceContentStorage.longParagraphs(in: source, from: 0, to: source.length)
            XCTAssertEqual(geometry.paragraphs, expected)
            XCTAssertEqual(geometry.paragraphs.count, 1,
                           "A long paragraph can span several individually short native lines")
            XCTAssertEqual(geometry.index.hasFormFeed, true)
            XCTAssertEqual(geometry.index.lines.length, source.length)
            XCTAssertTrue(geometry.index.lines.hasNativeOnlySeparators)
        }
        for length in [limit - 1, limit, limit + 1] {
            let source = (String(repeating: "z", count: length - 2) + "\r\n") as NSString
            let geometry = SourceContentStorage.initialGeometry(in: source)
            XCTAssertEqual(geometry.paragraphs.count, length > limit ? 1 : 0)
            XCTAssertEqual(geometry.paragraphs.first?.bodyEnd, length > limit ? length - 2 : nil)
            XCTAssertEqual(geometry.index.lines.lineCount, 2)
            XCTAssertFalse(geometry.index.hasFormFeed)
        }
    }

    func testLongParagraphSlicesKeepRealCoordinatesAcrossModesEditsAndTerminators() throws {
        let doc = SourceContentStorage()
        let emoji = "👩🏽‍💻", head = "head\r\n"
        let line = String(repeating: "x", count: 8_191) + emoji + "\tمرحبا עברית " +
            String(repeating: "z", count: 130_000)
        for ending in ["", "\n", "\r\n", "\r", "\u{2029}"] {
            let source = head + line + ending, ns = source as NSString
            let buffer = NSTextStorage(string: source)
            doc.install(buffer, paragraphs: SourceContentStorage.longParagraphs(in: ns, from: 0, to: ns.length))
            func ranges(_ reverse: Bool = false) -> [NSRange] {
                var result = [NSRange]()
                _ = doc.enumerateTextElements(from: nil, options: reverse ? .reverse : []) { element in
                    guard let p = element as? NSTextParagraph, let range = element.elementRange else {
                        XCTFail("Missing native paragraph range"); return false
                    }
                    let r = NSRange(range, in: doc)
                    XCTAssertTrue(p.attributedString.string.utf8.elementsEqual(buffer.attributedSubstring(from: r).string.utf8))
                    if NSMaxRange(r) < buffer.length {
                        XCTAssertEqual(buffer.mutableString.rangeOfComposedCharacterSequence(at: NSMaxRange(r)).location,
                                       NSMaxRange(r))
                    }
                    result.append(r)
                    return true
                }
                return result
            }
            doc.wrapsLongParagraphs = true
            let full = ranges()
            XCTAssertEqual(full.first?.location, 0)
            XCTAssertEqual(full.last.map(NSMaxRange), ns.length)
            XCTAssertTrue(zip(full, full.dropFirst()).allSatisfy { NSMaxRange($0.0) == $0.1.location })
            XCTAssertEqual(ranges(true), full.reversed())
            let emojiRange = ns.range(of: emoji)
            XCTAssertTrue(full.contains { NSIntersectionRange($0, emojiRange) == emojiRange })
            doc.wrapsLongParagraphs = false
            let trimmed = ranges()
            XCTAssertLessThan(trimmed.count, full.count)
            XCTAssertEqual(ranges(true), trimmed.reversed())
            if !ending.isEmpty {
                XCTAssertEqual(trimmed.last, NSRange(location: ns.length - (ending as NSString).length,
                                                     length: (ending as NSString).length))
            }
            XCTAssertTrue(buffer.string.utf8.elementsEqual(source.utf8))
        }

        let half = String(repeating: "a", count: 40_000)
        let split = half + "\r\n" + half
        let buffer = NSTextStorage(string: split)
        doc.install(buffer, paragraphs: [])
        XCTAssertTrue(doc.paragraphs.isEmpty)
        buffer.replaceCharacters(in: NSRange(location: 40_000, length: 2), with: "")
        XCTAssertEqual(doc.paragraphs.map(\.end), [80_000], "Joining short lines must enter bounded layout")
        buffer.replaceCharacters(in: NSRange(location: 40_000, length: 0), with: "\r\n")
        XCTAssertTrue(doc.paragraphs.isEmpty, "Splitting back must restore ordinary native paragraphs")
        XCTAssertTrue(buffer.string.utf8.elementsEqual(split.utf8))
    }

    func testLongParagraphHeadEditsPreserveOffsetsAndReclassifyJoinedCRLF() {
        let limit = SourceContentStorage.paragraphLimit
        let body = String(repeating: "x", count: limit)
        let buffer = NSTextStorage(string: String(body.dropLast()) + "\r" + body + "\n" + body + "尾")
        let storage = SourceContentStorage()
        storage.install(buffer, paragraphs: SourceContentStorage.initialGeometry(in: buffer.mutableString).paragraphs)
        func editHead(_ length: Int, with replacement: String) {
            buffer.replaceCharacters(in: NSRange(location: limit, length: length), with: replacement)
            let rebuilt = SourceContentStorage.longParagraphs(in: buffer.mutableString, from: 0, to: buffer.length)
            XCTAssertEqual(storage.paragraphs.sorted { $0.start < $1.start }, rebuilt)
        }
        editHead(1, with: "文")
        editHead(0, with: "👋")
        editHead(2, with: "")
        editHead(limit, with: "")
        XCTAssertEqual(storage.paragraphs.first(where: { $0.start == 0 })?.end, limit + 1)
    }

    func testUnterminatedTailCanCrossTheThresholdAndRejoinCRLFWithoutStaleRanges() {
        let initial = String(repeating: "a", count: SourceContentStorage.paragraphLimit) + "尾"
        let buffer = NSTextStorage(string: initial), storage = SourceContentStorage()
        storage.install(buffer, paragraphs: SourceContentStorage.longParagraphs(
            in: buffer.mutableString, from: 0, to: buffer.length))
        var lines = NativeTextLineIndex(buffer.mutableString)
        func edit(_ range: NSRange, _ text: String) {
            buffer.replaceCharacters(in: range, with: text)
            lines.replace(in: range, replacementLength: text.utf16.count, text: buffer.mutableString)
            let expected = NativeTextLineIndex(buffer.mutableString)
            XCTAssertEqual(lines.lineCount, expected.lineCount)
            XCTAssertEqual((0...lines.lineCount).map { lines.offset(atLine: $0) },
                           (0...expected.lineCount).map { expected.offset(atLine: $0) })
            let rebuilt = SourceContentStorage.longParagraphs(in: buffer.mutableString, from: 0, to: buffer.length)
            XCTAssertEqual(storage.paragraphs.map(\.bodyEnd), rebuilt.map(\.bodyEnd))
            XCTAssertEqual(storage.paragraphs.map(\.end), rebuilt.map(\.end))
        }
        edit(NSRange(location: buffer.length - 1, length: 1), "")
        XCTAssertTrue(storage.paragraphs.isEmpty)
        edit(NSRange(location: buffer.length, length: 0), "尾")
        edit(NSRange(location: buffer.length, length: 0), "\r\n")
        edit(NSRange(location: buffer.length - 2, length: 0), "端")
        edit(NSRange(location: buffer.length - 2, length: 2), "")
        edit(NSRange(location: buffer.length - 1, length: 1), "")
        XCTAssertEqual(buffer.string, initial)
    }

    func testExactBoundarySourceAndManyShortRowsRemainUsableAfterMountCloseAndReopen() async throws {
        guard let dir = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT to exercise the real 32 MiB boundary and control")
        }
        let root = URL(fileURLWithPath: dir)
        for relative in ["边界测试/刚好小于32MiB.csv", "tables/100000行.csv"] {
            let sourceURL = root.appending(path: relative), original = try Data(contentsOf: sourceURL)
            let isGiant = relative.hasPrefix("边界")
            if isGiant { XCTAssertEqual(original.count, (32 << 20) - 1) }
            let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).csv")
            try original.write(to: copy)
            defer { try? FileManager.default.removeItem(at: copy) }
            let clock = ContinuousClock(), open = clock.now
            let file = FileTab(path: copy.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            let ready = clock.now
            XCTAssertEqual(!file.nativeContentStorage.paragraphs.isEmpty, isGiant)
            let host = NSHostingView(rootView: SourceTextEditor(file: file, font: TerminalFont.editor(),
                palette: .theme(dark: false), wrapLines: false, isFocused: false))
            let window = NSWindow(contentRect: NSRect(x: -2_000, y: -2_000, width: 800, height: 520),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let start = clock.now
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let mounted = clock.now
            let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
            XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
            XCTAssertTrue(Data(editor.string.utf8) == original)
            if isGiant {
                let old = file.nativeTextStorage.length
                XCTAssertEqual(editor.lineNumber(atUTF16Offset: old), 3)
                let tail = NSRange(location: old - 8, length: 2)
                let inputStart = clock.now
                editor.insertText("XY", replacementRange: tail)
                print("Boundary synchronous tail edit: \(inputStart.duration(to: clock.now))")
                XCTAssertTrue(file.isDirty)
                var expected = original
                expected.replaceSubrange(tail.location..<NSMaxRange(tail), with: "XY".utf8)
                await file.save()
                XCTAssertEqual(try Data(contentsOf: copy), expected)
                editor.breakUndoCoalescing()
                while file.documentUndoManager.groupingLevel > 0 { file.documentUndoManager.endUndoGrouping() }
                file.documentUndoManager.undo()
                await file.save()
                XCTAssertEqual(try Data(contentsOf: copy), original)
            }
            let oldStorage = file.nativeTextStorage
            let closeStart = clock.now
            file.retireContent()
            let retired = clock.now
            XCTAssertNil(file.nativeDocument)
            XCTAssertEqual(oldStorage.length, 0)
            XCTAssertNil(file.editorCoordinator)
            let reopened = FileTab(path: copy.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await reopened.waitForText()
            let reread = clock.now
            XCTAssertEqual(Data(reopened.text.utf8), original)
            XCTAssertEqual(try Data(contentsOf: sourceURL), original)
            print("CSV source benchmark \(relative): background read/preparation \(open.duration(to: ready)), synchronous mount \(start.duration(to: mounted)), synchronous retirement \(closeStart.duration(to: retired)), fresh read/preparation \(retired.duration(to: reread))")
            reopened.retireContent()
        }
    }

    func testSourceLayoutAndFindAcrossMinifiedHTMLJSONPlainTextAndMultilineControls() async throws {
        let token = "ONLY_END_TOKEN"
        let payload = String(repeating: "sample01", count: 128)
        let htmlRow = ##"<article class="note"><a href="#about">Note</a><span>"## + payload + "</span></article>"
        let jsonRow = #"{ "name": "note", "value": ""# + payload + #"" }"#
        for (suffix, start, row, separator, end) in [
            ("html", "<html><head><style>.note{color:blue}</style></head><body>", htmlRow, "", "<p>\(token)</p></body></html>"),
            ("json", "[", jsonRow, ",", #",{"last":"ONLY_END_TOKEN"}]"#),
            ("txt", "", "plain words and digits 123456789", " ", token)
        ] {
            for minified in [false, true] {
                let delimiter = separator + (minified ? "" : "\n")
                let source = start + Array(repeating: row, count: 4096).joined(separator: delimiter) + end
                if suffix == "json" { _ = try JSONSerialization.jsonObject(with: Data(source.utf8)) }
                let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).\(suffix)")
                let bytes = Data(source.utf8)
                try bytes.write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let clock = ContinuousClock(), opened = clock.now
                let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                try await file.waitForText()
                let arrived = clock.now
                XCTAssertEqual(!file.nativeContentStorage.paragraphs.isEmpty, minified)
                _ = file.setFilePreview(false)
                let host = NSHostingView(rootView: SourceTextEditor(file: file, font: TerminalFont.editor(),
                    palette: .theme(dark: false), wrapLines: false, isFocused: false))
                let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 420),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let attach = clock.now
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let frame = clock.now
                let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
                XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
                XCTAssertEqual(editor.syntaxCoordinator != nil, suffix != "txt")
                if suffix != "txt" {
                    // Each fixture exercises a different native display contract.
                    // Inspect actual colors at visible glyph ranges, not parser state.
                    let end = clock.now.advanced(by: .seconds(10))
                    let base = EditorPalette.theme(dark: false).text
                    var colors = Set<NSColor>()
                    repeat {
                        editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
                        editor.layoutSubtreeIfNeeded()
                        let visible = editor.syntaxVisibleRanges()
                        colors.removeAll()
                        if minified {
                            for run in SyntaxForegroundRun.installed(in: visible, on: editor.nativeLayoutManager) {
                                if let color = run.color, color != base { colors.insert(color) }
                            }
                        } else {
                            for range in visible.rangeView {
                                file.nativeTextStorage.enumerateAttribute(.foregroundColor, in: NSRange(range)) { value, _, _ in
                                    if let color = value as? NSColor, color != base { colors.insert(color) }
                                }
                            }
                        }
                        if colors.count < 2 { try await Task.sleep(for: .milliseconds(15)) }
                    } while colors.count < 2 && clock.now < end
                    XCTAssertGreaterThanOrEqual(colors.count, 2, "\(suffix) native viewport must paint real tokens")
                    print("Source syntax \(suffix), minified=\(minified): first two token colors after mount \(frame.duration(to: clock.now))")
                }
                let target = (source as NSString).range(of: token)
                XCTAssertEqual(editor.lineNumber(atUTF16Offset: target.location), minified ? 1 : 4096)
                file.textFind.present()
                file.textFind.query = token
                let deadline = clock.now.advanced(by: .seconds(8))
                while clock.now < deadline, file.textFind.currentMatch != target {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(file.textFind.currentMatch, target)
                XCTAssertEqual(editor.selectedRange(), target)
                XCTAssertEqual(file.nativeTextStorage.attributedSubstring(from: target).string, token)
                let pasteboard = NSPasteboard.withUniqueName()
                XCTAssertTrue(editor.writeSelection(to: pasteboard, types: editor.writablePasteboardTypes))
                XCTAssertEqual(pasteboard.string(forType: .string), token)
                pasteboard.releaseGlobally()
                file.textFind.dismiss()
                XCTAssertEqual(try Data(contentsOf: url), bytes)
                let oldStorage = file.nativeTextStorage
                file.retireContent()
                XCTAssertNil(editor.syntaxCoordinator)
                XCTAssertNil(file.textFind.target)
                XCTAssertNil(file.nativeDocument)
                XCTAssertEqual(oldStorage.length, 0)
                print("Source benchmark \(suffix), minified=\(minified), bytes=\(bytes.count): read/prep \(opened.duration(to: arrived)), native mount \(attach.duration(to: frame))")
            }
        }
    }

    func testLongMixedGlyphWidthsAreExactUntilTheLargestDrawableWidthAndTailStillWorks() async throws {
        let settings = AppSettings.shared
        let previous = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = previous }
        // A single non-ASCII glyph at the end must not make CoreText shape
        // an invisible 8 MiB paragraph just to decide it exceeds 24,576 pt.
        let bytes = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] == nil
            ? 8 << 20 : (32 << 20) - 1
        let target = "港", payload = bytes - target.utf8.count
        let source = String(repeating: "01234567", count: payload / 8)
            + String(repeating: "0", count: payload % 8) + target
        let data = Data(source.utf8)
        XCTAssertEqual(data.count, bytes)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).txt")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        let opened = ContinuousClock.now
        try await file.waitForText()
        let prepared = try XCTUnwrap(file.preparedLineWidths)
        let width = NativeMeasuredLineWidths(font: prepared.font, prepared: prepared.widths).maximum
        let limit = CGFloat(LongLineDisplayWidth.expanded.rawValue)
        XCTAssertGreaterThan(width, limit)
        XCTAssertLessThanOrEqual(width, limit + 1, "Cache an overflow witness, not the exact invisible natural width")
        let arrived = ContinuousClock.now
        let host = NSHostingView(rootView: SourceTextEditor(file: file, font: TerminalFont.editor(),
            palette: .theme(dark: false), wrapLines: false, longLineDisplayWidth: .showAll, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 700, height: 430),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
        let tail = NSRange(location: file.nativeTextStorage.length - target.utf16.count, length: target.utf16.count)
        try await reveal(tail, in: editor)
        XCTAssertEqual(file.nativeTextStorage.attributedSubstring(from: tail).string, target)
        // Larger real viewport geometries must not silently reuse an overflow
        // witness for the previous 24,576-point ceiling; nor should zoom.
        for (viewWidth, pointSize) in [(40_000.0, 18.0), (700.0, 13.0)] {
            editor.font = NSFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
            editor.configureWrapping(false, viewportWidth: viewWidth)
            XCTAssertEqual(editor.textContainer?.size.width ?? 0, max(limit, viewWidth), accuracy: 1)
            try await reveal(tail, in: editor)
            XCTAssertEqual(file.nativeTextStorage.attributedSubstring(from: tail).string, target)
        }
        let before = ContinuousClock.now
        editor.insertText("湾", replacementRange: tail)
        let typed = ContinuousClock.now
        XCTAssertEqual(file.nativeTextStorage.attributedSubstring(from: tail).string, "湾")
        await file.save()
        var expected = data
        expected.replaceSubrange((data.count - 3)..<data.count, with: "湾".utf8)
        XCTAssertEqual(try Data(contentsOf: url), expected)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("Mixed width: \(bytes) bytes, read+prepare \(opened.duration(to: arrived)); synchronous deep edit \(before.duration(to: typed)); Host process peak \(Double(usage.ru_maxrss) / 1_048_576) MiB")
    }

    func testDrawableBoundsUseRealFontsAndDoNotChangeShortMixedOrRTLWidths() {
        let limit = CGFloat(LongLineDisplayWidth.expanded.rawValue)
        for font in [NSFont.systemFont(ofSize: 12), NSFont.monospacedSystemFont(ofSize: 23, weight: .regular)] {
            for source in ["אבגדה مرحباً\t👋🏽e\u{301}", String(repeating: "مرحبا אבגדה👋🏽 ", count: 7500)] {
                let string = source as NSString, index = NativeTextLineIndex(string)
                let exact = NativeMeasuredLineWidths(index: index, text: string, font: font).maximum
                for requested in [limit, 40_000] {
                    let bounded = NativeMeasuredLineWidths(index: index, text: string, font: font,
                                                         measurementLimit: requested)
                    if exact <= requested { XCTAssertEqual(bounded.maximum, exact, accuracy: 0.001) }
                    else { XCTAssertGreaterThan(bounded.maximum, requested) }
                    XCTAssertEqual(bounded.rowsExceeding(requested), exact >= requested ? [0] : [])
                }
            }
        }
    }

    func testLargeMonospacedWidthsStayExactAfterUnicodeAndParagraphTransitions() {
        let buffer = NSMutableString(string: String(repeating: "q", count: 80_000) + "\r\ntail")
        var index = NativeTextLineIndex(buffer)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let widths = NativeMeasuredLineWidths(index: index, text: buffer, font: font)
        for (range, inserted) in [
            (NSRange(location: 77_000, length: 2), "abc"),
            (NSRange(location: 512, length: 0), "👋🏽"),
            (NSRange(location: 999, length: 0), "\t"),
            (NSRange(location: 40_000, length: 0), "\r\n"),
            (NSRange(location: 40_000, length: 2), "")
        ] {
            buffer.replaceCharacters(in: range, with: inserted)
            let changed = index.replace(in: range, replacementLength: inserted.utf16.count, text: buffer)
            widths.replace(changed, index: index, text: buffer)
            let fresh = NativeMeasuredLineWidths(index: NativeTextLineIndex(buffer), text: buffer, font: font)
            XCTAssertEqual(widths.maximum, fresh.maximum, accuracy: 0.001)
            XCTAssertEqual(widths.count, fresh.count)
        }
    }

    func testLineWidthMaximumSurvivesTiesRemovalAndFoldChanges() async throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let source = "longer\r\nlonger\u{2028}medium\nlonger\n"
        let storage = NSTextStorage(string: source)
        let buffer = storage.mutableString
        var index = NativeTextLineIndex(buffer)
        let descriptor = try NSKeyedArchiver.archivedData(withRootObject: font.fontDescriptor,
                                                          requiringSecureCoding: true)
        let measured = await NativeMeasuredLineWidths.prepareAsync(
            source, index: index, descriptorData: descriptor, fontSize: font.pointSize,
            tabInterval: NativeCodeTextView.tabInterval, measurementLimit: .greatestFiniteMagnitude
        )
        let prepared = try XCTUnwrap(measured)
        let cached = NativeMeasuredLineWidths(font: font, prepared: prepared)
        let synchronous = NativeMeasuredLineWidths(index: index, text: buffer, font: font)
        let currentWidths = [cached, synchronous]

        func compare() {
            let full = NativeMeasuredLineWidths(index: NativeTextLineIndex(buffer), text: buffer, font: font)
            for widths in currentWidths {
                XCTAssertEqual(widths.count, full.count)
                XCTAssertEqual(widths.maximum, full.maximum)
                for candidate in [[1..<2], [0..<1, 2..<3], [0..<index.lineCount], [1..<2]] {
                    let folds = candidate.filter { $0.upperBound <= index.lineCount }
                    XCTAssertEqual(widths.maximum(excluding: folds), full.maximum(excluding: folds))
                }
            }
        }
        compare()
        // Leave a tie, remove the last visible widest row, then remove the hidden one.
        for (row, contentLength, inserted) in [(0, 6, "a"), (3, 6, "b"), (1, 6, "👋🏽"), (2, 6, "c\r\nwide"), (0, 1, "         ")] {
            let start = index.offset(atLine: row)
            let change = NSRange(location: start, length: contentLength)
            buffer.replaceCharacters(in: change, with: inserted)
            let changed = index.replace(in: change, replacementLength: inserted.utf16.count, text: buffer)
            for widths in currentWidths { widths.replace(changed, index: index, text: buffer) }
            compare()
        }
        let whole = NSRange(location: 0, length: index.length)
        buffer.setString("")
        let deleted = index.replace(in: whole, replacementLength: 0, text: buffer)
        for widths in currentWidths { widths.replace(deleted, index: index, text: buffer) }
        compare()
    }

    func testReleaseTiedNativeLineWidthsAfterRepeatedTyping() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_LINE_WIDTH_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BAILEY_LINE_WIDTH_BENCHMARK=1 for the 100,000-row native width probe.")
        }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let line = "        a repeated trajectory of identical width"
        let source = String(repeating: line + "\n", count: 100_000)
        let storage = NSTextStorage(string: source)
        let buffer = storage.mutableString
        var index = NativeTextLineIndex(buffer)
        let descriptor = try NSKeyedArchiver.archivedData(withRootObject: font.fontDescriptor,
                                                          requiringSecureCoding: true)
        let measured = await NativeMeasuredLineWidths.prepareAsync(
            source, index: index, descriptorData: descriptor, fontSize: font.pointSize,
            tabInterval: NativeCodeTextView.tabInterval, measurementLimit: .greatestFiniteMagnitude
        )
        let widths = NativeMeasuredLineWidths(font: font, prepared: try XCTUnwrap(measured))
        let folded = [20_000..<40_000, 70_000..<95_000]
        let expected = CGFloat(line.utf16.count) * font.maximumAdvancement.width
        XCTAssertEqual(widths.maximum(excluding: folded), expected)
        var samples = [Double]()
        func time() -> Double {
            var stamp = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &stamp)
            return Double(stamp.tv_sec) * 1_000 + Double(stamp.tv_nsec) / 1_000_000
        }
        for edit in 0..<33 {
            let row = 700 + edit * 31
            let position = index.offset(atLine: row) + 1
            for (removed, inserted) in [(1, ""), (0, " ")] {
                let change = NSRange(location: position, length: removed)
                let clock = time()
                buffer.replaceCharacters(in: change, with: inserted)
                let changed = index.replace(in: change, replacementLength: inserted.utf16.count, text: buffer)
                widths.replace(changed, index: index, text: buffer)
                let visible = widths.maximum(excluding: folded)
                if edit >= 3, removed == 1 { samples.append(time() - clock) }
                XCTAssertEqual(changed.replaced, row..<(row + 1))
                XCTAssertEqual(changed.inserted, row..<(row + 1))
                XCTAssertEqual(visible, expected)
                XCTAssertEqual(widths.maximum, expected)
            }
        }
        XCTAssertEqual(samples.count, 30)
        XCTAssertEqual(storage.string, source)
        samples.sort()
        print("LINE_WIDTH_TIES rows=100000 cpu_p50_ms=\(samples[15]) cpu_p95_ms=\(samples[28]) cpu_max_ms=\(samples[29])")
    }

    func testDistantWrappedTargetIsInItsRealSourceSliceAfterRepeatedModeChanges() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).txt")
        let targetText = "🧭真实目标", unit = String(repeating: "abcdefgh", count: 8192)
        let prefix = String(repeating: unit, count: 16)
        let source = "head\r\n" + prefix + targetText + unit + "\r\n"
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let makeEditor: (Bool, LongLineDisplayWidth) -> SourceTextEditor = { wraps, width in
            SourceTextEditor(file: file, font: TerminalFont.editor(), palette: .theme(dark: false),
                             wrapLines: wraps, longLineDisplayWidth: width, isFocused: false)
        }
        let host = NSHostingView(rootView: makeEditor(false, .standard))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 680, height: 430),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { file.retireContent(); window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
        let range = (source as NSString).range(of: targetText)
        for mode in [(true, LongLineDisplayWidth.standard), (false, .compact), (false, .showAll), (true, .standard)] {
            host.rootView = makeEditor(mode.0, mode.1)
            host.layoutSubtreeIfNeeded()
            let actual = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
            XCTAssertTrue(actual === editor)
            let expanded = mode.0 || mode.1 == .showAll
            XCTAssertEqual(file.nativeContentStorage.wrapsLongParagraphs, expanded)
            if expanded {
                let slice = try XCTUnwrap(file.nativeContentStorage.displayRange(at: range.location))
                XCTAssertLessThan(NSRange(slice, in: file.nativeContentStorage).length, 16384)
                let before = ContinuousClock.now
                try await reveal(range, in: editor)
                print("Source navigation to UTF-16 \(range.location), \(mode): \(before.duration(to: .now))")
            }
            if mode.1 == .showAll {
                let initialSize = window.contentView!.bounds.size
                window.setContentSize(NSSize(width: 520, height: initialSize.height))
                host.layoutSubtreeIfNeeded()
                editor.enclosingScrollView?.layoutSubtreeIfNeeded()
                await Task.yield()
                XCTAssertEqual(editor.frame.width, CGFloat(LongLineDisplayWidth.expanded.rawValue), accuracy: 1,
                               "Full display is not ordinary viewport wrapping after resize")
                try await reveal(range, in: editor)
            }
            editor.setSelectedRange(range)
            XCTAssertEqual(file.nativeTextStorage.attributedSubstring(from: editor.selectedRange()).string, targetText)
            XCTAssertEqual(editor.lineNumber(atUTF16Offset: range.location), 2)
            XCTAssertEqual((file.text as NSString).range(of: targetText), range)
        }
    }

    private func mount(
        _ text: String, font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular),
        width: CGFloat = 900, wraps: Bool = false,
        viewportHeight: CGFloat = 600, appearance: NSAppearance.Name? = nil
    ) -> (window: NSWindow, scroll: NSScrollView, editor: NativeCodeTextView) {
        let editor = NativeCodeTextView()
        editor.font = font
        editor.string = text
        let scroll = NativeEditorScrollView(frame: CGRect(x: 0, y: 0, width: width, height: viewportHeight))
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
        editor.configureWrapping(wraps, viewportWidth: width)
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = SourceEditorContainer(scrollView: scroll)
        window.orderFront(nil)
        scroll.layoutSubtreeIfNeeded()
        // The container reserves its line-number gutter after the initial size.
        // Match the App's geometry update using the actual native clip width.
        editor.configureWrapping(wraps, viewportWidth: scroll.contentView.bounds.width)
        editor.layoutSubtreeIfNeeded()
        return (window, scroll, editor)
    }

    private var realSVGURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("BaileyTests/Fixtures/SVG/long-path-regression.svg")
    }

    private func assertSVGPathsPaint(in view: NSView, editor: NativeCodeTextView,
                                     paneWidth: CGFloat, file: StaticString = #filePath,
                                     line: UInt = #line) throws {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let gutterWidth = try XCTUnwrap(editor.gutterView).preferredWidth
        let font = try XCTUnwrap(editor.font)
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let scaleX = CGFloat(image.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(image.pixelsHigh) / view.bounds.height
        let left = Int((gutterWidth + 40) * scaleX)
        let right = min(image.pixelsWide, Int((gutterWidth + 155) * scaleX))
        for row in 32...39 {
            let top = Int(CGFloat(row - 1) * lineHeight * scaleY)
            let bottom = min(image.pixelsHigh, Int(CGFloat(row) * lineHeight * scaleY))
            let ink = (top..<bottom).reduce(0) { count, y in
                count + (left..<right).filter { x in
                    guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                    else { return false }
                    return pixel.redComponent < 0.65
                        && pixel.greenComponent < 0.65
                        && pixel.blueComponent < 0.65
                }.count
            }
            XCTAssertGreaterThan(ink, 10,
                "SVG line \(row) blank at width=\(paneWidth), textWidth=\(editor.frame.width)",
                file: file, line: line)
        }
    }

    private func viewport(_ editor: NativeCodeTextView) -> NSRange? {
        editor.layoutSubtreeIfNeeded()
        editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        return editor.nativeLayoutManager.textViewportLayoutController.viewportRange
            .map { NSRange($0, in: editor.nativeContentManager) }
    }

    private func reveal(_ target: NSRange, in editor: NativeCodeTextView) async throws {
        editor.scrollRangeToVisible(target)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            editor.enclosingScrollView?.layoutSubtreeIfNeeded()
            if let range = viewport(editor),
               range.location <= target.location,
               NSMaxRange(range) >= NSMaxRange(target) {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("TextKit 2 viewport must include \(target); actual=\(String(describing: viewport(editor)))")
    }

    func testNativeViewportOnlyMaterializesVisibleParagraphsAfterDistantVisits() async throws {
        let line = "let target = \"中文 👋\" // repeated line\r\n"
        let source = String(repeating: line, count: 10_000)
        for wraps in [false, true] {
            let (window, _, editor) = mount(source, width: wraps ? 300 : 900, wraps: wraps)
            defer { window.close() }
            let counter = NativeParagraphCounter()
            editor.nativeContentManager.delegate = counter
            for row in [0, 2_500, 7_500, 1_000, 9_999, 0, 5_000, 10_000] {
                let offset = min(row * line.utf16.count, source.utf16.count)
                try await reveal(NSRange(location: offset, length: 0), in: editor)
            }
            XCTAssertLessThan(counter.requested, 1_000,
                              "The native editor must not materialize unseen paragraphs")
        }
    }

    func testAccessibilityLineQueriesDoNotLayOutUnwrappedMarkdownPrefix() throws {
        let block = "# 章节 🧭\r\n\r\n| 名称 | Value |\r\n| --- | ---: |\r\n| 示例 | 42 |\r\n"
        let source = String(repeating: block, count: 4_000) + "末尾"
        let unitsPerBlock = block.utf16.count
        let (window, _, editor) = mount(source, width: 350)
        defer { window.close() }
        let counter = NativeParagraphCounter()
        editor.nativeContentManager.delegate = counter
        var samples: [Double] = []
        for blockIndex in (3_960..<3_990).reversed() {
            let start = ProcessInfo.processInfo.systemUptime
            let row = editor.accessibilityLine(for: blockIndex * unitsPerBlock + 1)
            samples.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            XCTAssertEqual(row, blockIndex * 5)
        }
        samples.sort()
        let median = (samples[14] + samples[15]) / 2
        print("BAILEY_AX_LINE_20000 p50_ms=\(median) p95_ms=\(samples[28]) max_ms=\(samples[29]) paragraphs=\(counter.requested)")
        XCTAssertEqual(counter.requested, 0, "A line query must not realize offscreen paragraphs")
        XCTAssertEqual(editor.string, source)
    }

    func testAccessibilityLineQueriesMatchAppKitAcrossEditsAndWrapping() throws {
        let mixed = "🧭甲\r\nè\u{0085}乙\u{2028}🚀ب\u{2029}尾"
        let cases = ["", "single 👩‍🚀", mixed, "🧭\n一\n\n末尾\n", "ab\r\ncd\r\nef",
                     "a\rb\u{0085}c\u{2028}d\u{2029}e", "a\u{000B}b\tc\nd", "a\u{000C}b\nc",
                     String(repeating: "混排 👩‍🚀abc ", count: 30)]
        for wraps in [false, true] {
            for source in cases {
                let (window, _, editor) = mount(source, width: 120, wraps: wraps)
                defer { window.close() }
                let reference = NSTextView(usingTextLayoutManager: true)
                reference.font = editor.font
                reference.textContainerInset = editor.textContainerInset
                reference.textContainer?.size = editor.textContainer?.size ?? .zero
                reference.textContainer?.lineBreakMode = editor.textContainer?.lineBreakMode ?? .byWordWrapping
                let storage = try XCTUnwrap(editor.textStorage)
                func check() {
                    reference.textStorage?.setAttributedString(storage)
                    for offset in 0...editor.nativeContentManager.length {
                        XCTAssertEqual(editor.accessibilityLine(for: offset),
                                       reference.accessibilityLine(for: offset),
                                       "UTF-16 offset \(offset), wrapping \(wraps), source \(source.debugDescription)")
                    }
                    let lastLine = reference.accessibilityLine(for: editor.nativeContentManager.length)
                    for line in 0...lastLine {
                        XCTAssertEqual(editor.accessibilityRange(forLine: line),
                                       reference.accessibilityRange(forLine: line),
                                       "Line \(line), wrapping \(wraps), source \(source.debugDescription)")
                    }
                }
                check()
                let offset = source == mixed ? (source as NSString).range(of: "ب").location : 0
                editor.setSelectedRange(NSRange(location: offset, length: 0))
                editor.insertText("Z\u{000C}\n", replacementRange: NSRange(location: NSNotFound, length: 0))
                check()
                editor.undoManager?.undo()
                check()
                XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
            }
        }
    }

    func testAccessibilityRangeQueriesDoNotLayOutUnwrappedMarkdownPrefix() throws {
        let heading = "# 章节 🧭\r\n"
        let block = heading + "\r\n| 名称 | Value |\r\n| --- | ---: |\r\n| 示例 | 42 |\r\n"
        let source = String(repeating: block, count: 4_000) + "末尾"
        let unitsPerBlock = block.utf16.count
        let (window, _, editor) = mount(source, width: 350)
        defer { window.close() }
        let counter = NativeParagraphCounter()
        editor.nativeContentManager.delegate = counter
        var samples: [Double] = []
        for blockIndex in (3_960..<3_990).reversed() {
            let start = ProcessInfo.processInfo.systemUptime
            let range = editor.accessibilityRange(forLine: blockIndex * 5)
            samples.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            XCTAssertEqual(range, NSRange(location: blockIndex * unitsPerBlock, length: heading.utf16.count))
        }
        samples.sort()
        let median = (samples[14] + samples[15]) / 2
        print("BAILEY_AX_RANGE_20000 p50_ms=\(median) p95_ms=\(samples[28]) max_ms=\(samples[29]) paragraphs=\(counter.requested)")
        XCTAssertEqual(counter.requested, 0, "A range query must not realize offscreen paragraphs")
        XCTAssertEqual(editor.string, source)
    }

    func testCurrentSourceFileKeepsCorrectViewportAndHitTesting() async throws {
        let sourceFile = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Bailey/Files/FileTreeModel.swift")
        let source = try String(contentsOf: sourceFile, encoding: .utf8)
        let (window, scroll, editor) = mount(source)
        defer { window.close() }
        for offset in [0, source.utf16.count / 4, source.utf16.count / 2,
                       3 * source.utf16.count / 4, source.utf16.count - 1, 0] {
            try await reveal(NSRange(location: offset, length: 1), in: editor)
            let rect = editor.firstRect(forCharacterRange: NSRange(location: offset, length: 1),
                                        actualRange: nil)
            XCTAssertTrue(rect.minY.isFinite)
            XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.minY, -1)
        }
        XCTAssertEqual(editor.string, source)
    }

    func testGutterParagraphNumbersMatchNativeSeparatorsAndCRLF() throws {
        for delimiter in ["\n", "\r\n", "\r", "\u{2029}", "\u{2028}x\n"] {
            let source = (0..<1_000).map { "let value\($0) = 1" + delimiter }.joined()
            let (window, _, editor) = mount(source, width: 350)
            defer { window.close() }
            let index = NativeTextLineIndex(source as NSString)
            for row in [0, 1, index.lineCount / 4, index.lineCount / 2, index.lineCount - 1] {
                let position = index.offset(atLine: row)
                let expected = index.row(at: position) + 1
                XCTAssertEqual(editor.lineNumber(atUTF16Offset: position), expected,
                               "Native line labels follow LF source rows")
            }
            editor.showsLineNumbers = true
            XCTAssertNotNil(editor.gutterView)
        }
    }

    func testNativeGutterKeepsEditorThemeBackgroundInBothAppearances() throws {
        for dark in [false, true] {
            let (window, scroll, editor) = mount(
                "first line\nsecond line\n", width: 480,
                appearance: dark ? .darkAqua : .aqua
            )
            defer { window.close() }
            let palette = EditorPalette.theme(dark: dark)
            editor.backgroundColor = palette.background
            scroll.backgroundColor = palette.background
            editor.showsLineNumbers = true
            let gutter = try XCTUnwrap(editor.gutterView)
            gutter.textColor = palette.gutterText
            gutter.selectedLineTextColor = palette.text
            scroll.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds)?
                .retagging(with: .sRGB))
            gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
            var pixel = [Int](repeating: 0, count: bitmap.samplesPerPixel)
            bitmap.getPixel(&pixel, atX: 2, y: bitmap.pixelsHigh / 2)
            let maximum = CGFloat((1 << bitmap.bitsPerSample) - 1)
            let expected = try XCTUnwrap(palette.background.usingColorSpace(.sRGB))
            XCTAssertEqual(CGFloat(pixel[0]) / maximum, expected.redComponent, accuracy: 0.035,
                           "The gutter must not use system gray instead of the editor theme")
            XCTAssertEqual(CGFloat(pixel[1]) / maximum, expected.greenComponent, accuracy: 0.035)
            XCTAssertEqual(CGFloat(pixel[2]) / maximum, expected.blueComponent, accuracy: 0.035)
        }
    }

    func testNativeGutterSelectedLineAndLargeDocumentWidth() throws {
        let (window, scroll, editor) = mount("one\ntwo\n", width: 480)
        defer { window.close() }
        editor.showsLineNumbers = true
        editor.highlightSelectedLine = true
        let gutter = try XCTUnwrap(editor.gutterView)
        let activeRow = NSColor(calibratedRed: 0.73, green: 0.15, blue: 0.28, alpha: 1)
        gutter.selectedLineHighlightColor = activeRow
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.layoutSubtreeIfNeeded()
        gutter.needsDisplay = true
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
        gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
        let found = (0..<bitmap.pixelsHigh).contains { y in
            guard let color = bitmap.colorAt(x: 2, y: y)?.usingColorSpace(.deviceRGB) else {
                return false
            }
            return color.redComponent - color.greenComponent > 0.35
                && color.redComponent - color.blueComponent > 0.25
        }
        XCTAssertTrue(found, "The selected line must retain its gutter background highlight")
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: editor.gutterNumberFont]).width
        XCTAssertEqual(gutter.preferredWidth, ceil(digitWidth + 12), accuracy: 1)
        editor.string = String(repeating: "x\n", count: 100_000)
        XCTAssertGreaterThan(gutter.preferredWidth, 35,
                             "Six-digit line numbers must not be clipped by a fixed gutter width")
    }

    func testSelectedTextRangeKeepsAllTouchedGutterNumbersHighlighted() throws {
        for dark in [false, true] {
            let (window, scroll, editor) = mount("first\nsecond\nthird", width: 480,
                appearance: dark ? .darkAqua : .aqua)
            defer { window.close() }
            editor.showsLineNumbers = true
            editor.highlightSelectedLine = true
            let gutter = try XCTUnwrap(editor.gutterView)
            gutter.backgroundColor = .black
            gutter.textColor = .white
            gutter.selectedLineTextColor = .red
            gutter.selectedLineHighlightColor = .black
            // Selected text tints its line numbers; only the insertion caret
            // receives a row background.
            editor.setSelectedRange(NSRange(location: 2, length: 7))
            scroll.layoutSubtreeIfNeeded()
            gutter.needsDisplay = true
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
            gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsHigh) / gutter.bounds.height
            let lineHeight = ceil(NSLayoutManager().defaultLineHeight(
                for: try XCTUnwrap(editor.font))) * scale
            func coloredPixels(in image: NSBitmapImageRep, on row: Int) -> Int {
                let start = max(0, Int(CGFloat(row) * lineHeight))
                let end = min(bitmap.pixelsHigh, Int(CGFloat(row + 1) * lineHeight))
                return (start..<end).reduce(0) { total, y in
                    total + (0..<image.pixelsWide).filter { x in
                        guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                        else { return false }
                        return c.redComponent - c.greenComponent > 0.35
                            && c.redComponent - c.blueComponent > 0.35
                    }.count
                }
            }
            XCTAssertGreaterThan(coloredPixels(in: bitmap, on: 0), 3,
                "First selected row must tint its number")
            XCTAssertGreaterThan(coloredPixels(in: bitmap, on: 1), 3,
                "Second selected row must tint its number")
            XCTAssertEqual(coloredPixels(in: bitmap, on: 2), 0,
                "Unselected row must retain subdued number color")

            // Selection ending exactly at the next line's first offset must
            // not tint that untouched line or add the caret-only row fill.
            editor.setSelectedRange(NSRange(location: 0, length: 6))
            gutter.needsDisplay = true
            window.displayIfNeeded()
            let edge = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
            gutter.cacheDisplay(in: gutter.bounds, to: edge)
            XCTAssertGreaterThan(coloredPixels(in: edge, on: 0), 3)
            XCTAssertEqual(coloredPixels(in: edge, on: 1), 0,
                "A selection must not highlight the row at its exclusive end")
        }
    }

    func testEmptyNativeEditorStillPaintsFirstGutterNumber() throws {
        let (window, scroll, editor) = mount("", width: 450)
        defer { window.close() }
        editor.showsLineNumbers = true
        let gutter = try XCTUnwrap(editor.gutterView)
        gutter.backgroundColor = .black
        gutter.textColor = .white
        gutter.selectedLineTextColor = .white
        gutter.selectedLineHighlightColor = .black
        scroll.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
        gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
        let brightPixels = (0..<min(80, bitmap.pixelsHigh)).reduce(0) { count, y in
            count + (max(0, bitmap.pixelsWide - 40)..<max(1, bitmap.pixelsWide - 8)).filter { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                else { return false }
                return color.redComponent > 0.6 && color.greenComponent > 0.6
            }.count
        }
        XCTAssertGreaterThan(brightPixels, 4,
                             "An empty source file must display line number 1")
    }

    func testFinalBlankLineRetainsVisibleGutterNumber() throws {
        for source in ["one\n", "one\r\n"] {
            let (window, scroll, editor) = mount(source, width: 450)
            defer { window.close() }
            editor.showsLineNumbers = true
            let gutter = try XCTUnwrap(editor.gutterView)
            gutter.backgroundColor = .black
            gutter.textColor = .white
            gutter.selectedLineTextColor = .white
            gutter.selectedLineHighlightColor = .black
            editor.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
            scroll.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
            gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
            let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(editor.font)))
            let scale = CGFloat(bitmap.pixelsHigh) / gutter.bounds.height
            let start = min(bitmap.pixelsHigh - 1, Int(lineHeight * scale))
            let end = min(bitmap.pixelsHigh, Int(lineHeight * scale * 3))
            let bright = (start..<end).reduce(0) { count, y in
                count + (max(0, bitmap.pixelsWide - 40)..<max(1, bitmap.pixelsWide - 8)).filter { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                    else { return false }
                    return color.redComponent > 0.6 && color.greenComponent > 0.6
                }.count
            }
            XCTAssertGreaterThan(bright, 4,
                                 "The final empty line must show its own gutter number for \(source.debugDescription)")
        }
    }

    func testSelectedFinalBlankLineHighlightsItsOwnTextRow() throws {
        for source in ["one\n", "one\r\n"] {
            let (window, scroll, editor) = mount(source, width: 450)
            defer { window.close() }
            let clip = NativeCodeClipView(frame: scroll.contentView.frame)
            scroll.contentView = clip
            scroll.documentView = editor
            scroll.wantsLayer = true
            clip.installCaretRowBackdrop()
            scroll.backgroundColor = .black
            editor.backgroundColor = .clear
            editor.selectedLineHighlightColor = NSColor(srgbRed: 0.75, green: 0.13, blue: 0.27, alpha: 1)
            editor.highlightSelectedLine = true
            editor.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
            scroll.layoutSubtreeIfNeeded()
            editor.needsDisplay = true
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(clip.bitmapImageRepForCachingDisplay(in: clip.bounds))
            clip.cacheDisplay(in: clip.bounds, to: bitmap)
            let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(editor.font)))
            let scale = CGFloat(bitmap.pixelsHigh) / clip.bounds.height
            let rowPixels = Int(lineHeight * scale)
            let x = bitmap.pixelsWide - 60
            func redPixels(_ range: Range<Int>) -> Int {
                range.filter { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                    else { return false }
                    return color.redComponent - color.greenComponent > 0.35
                        && color.redComponent - color.blueComponent > 0.25
                }.count
            }
            XCTAssertGreaterThan(redPixels(rowPixels..<(2 * rowPixels)), 8,
                                 "The EOF caret must highlight the empty second row")
            XCTAssertEqual(redPixels(0..<rowPixels), 0,
                           "The preceding nonempty line must not be highlighted")
        }
    }

    func testEmptyEditorPaintsSelectedLineAtTheCaret() throws {
        let (window, scroll, editor) = mount("", width: 420, viewportHeight: 200)
        defer { window.close() }
        let clip = NativeCodeClipView(frame: scroll.contentView.frame)
        scroll.contentView = clip
        scroll.documentView = editor
        scroll.wantsLayer = true
        clip.installCaretRowBackdrop()
        scroll.backgroundColor = .black
        editor.backgroundColor = .clear
        editor.selectedLineHighlightColor = NSColor(
            srgbRed: 0.75, green: 0.13, blue: 0.27, alpha: 1
        )
        editor.highlightSelectedLine = true
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.layoutSubtreeIfNeeded()
        editor.needsDisplay = true
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(clip.bitmapImageRepForCachingDisplay(in: clip.bounds))
        clip.cacheDisplay(in: clip.bounds, to: bitmap)
        let y = min(bitmap.pixelsHigh - 1, 14)
        let x = bitmap.pixelsWide - 30
        let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(pixel.redComponent - pixel.greenComponent, 0.35,
                             "The empty document caret must retain the selected-line background")
    }

    func testGutterWidthUsesTheSameUserFontAsSourceText() throws {
        let font = NSFont(name: "Menlo", size: 26)
            ?? NSFont.monospacedSystemFont(ofSize: 26, weight: .regular)
        let source = String(repeating: "entry\n", count: 10_000)
        let (window, _, editor) = mount(source, font: font, width: 500)
        defer { window.close() }
        editor.showsLineNumbers = true
        let gutter = try XCTUnwrap(editor.gutterView)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: font]).width
        let expected = ceil(digitWidth * 5 + 12)
        XCTAssertEqual(gutter.preferredWidth, expected, accuracy: 1,
                       "Line numbers must use the editor font, not smaller system mono")
    }

    func testRepeatedNativeGutterGeometryPreservesExactWidthsWhenFontChanges() throws {
        let (window, _, editor) = mount(String(repeating: "line\n", count: 1_023), width: 520)
        defer { window.close() }
        editor.showsLineNumbers = true
        let gutter = try XCTUnwrap(editor.gutterView)
        let fonts: [NSFont] = [
            .monospacedSystemFont(ofSize: 17, weight: .regular),
            .systemFont(ofSize: 17, weight: .medium),
            .systemFont(ofSize: 25),
        ]
        for font in fonts {
            editor.font = font
            editor.updateGutter()
            let digit = (0...9).map {
                (String($0) as NSString).size(withAttributes: [.font: font]).width
            }.max() ?? 0
            let expected = ceil(digit * 4 + 2 * NativeLineNumberGutter.horizontalPadding)
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            for _ in 0..<2_000 { editor.updateGutter() }
            let ms = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e6
            print("EDITOR_GUTTER_WIDTH callbacks=2000 cpu_ms=\(ms)")
            XCTAssertEqual(gutter.preferredWidth, expected)
        }
    }

    func testGutterTransitionsAcrossDigitBoundariesWithoutShiftingTextUnderIt() throws {
        for wraps in [false, true] {
            let (window, scroll, editor) = mount("initial", width: 340, wraps: wraps)
            defer { window.close() }
            editor.showsLineNumbers = true
            let gutter = try XCTUnwrap(editor.gutterView)
            let font = try XCTUnwrap(editor.font)
            let digitWidth = ("8" as NSString).size(withAttributes: [.font: font]).width
            for rowCount in [1, 9, 10, 99, 100, 999, 1_000, 9_999, 10_000, 1] {
                let source = String(repeating: "q\n", count: rowCount - 1) + "last"
                editor.string = source
                editor.configureWrapping(wraps, viewportWidth: 340)
                window.contentView?.layoutSubtreeIfNeeded()
                scroll.layoutSubtreeIfNeeded()
                let expectedWidth = ceil(CGFloat(String(rowCount).count) * digitWidth + 12)
                XCTAssertEqual(gutter.preferredWidth, expectedWidth, accuracy: 1,
                    "Gutter width must follow live row count: \(rowCount)")
                XCTAssertEqual(editor.textContainerInset.width, 0, accuracy: 0.5)
                XCTAssertEqual(scroll.frame.minX, expectedWidth, accuracy: 1,
                    "The fixed gutter must own the width even when the number of digits changes")
                XCTAssertEqual(gutter.frame.maxX, scroll.frame.minX, accuracy: 0.5)
                let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(
                    for: editor.nativeLayoutManager.documentRange.location
                ))
                let leading = editor.convert(NSPoint(
                    x: fragment.layoutFragmentFrame.minX + editor.textContainerOrigin.x,
                    y: fragment.layoutFragmentFrame.minY
                ), to: gutter).x
                XCTAssertGreaterThanOrEqual(leading, gutter.bounds.maxX - 1,
                    "First glyph overlaps gutter after crossing \(rowCount) lines")
                XCTAssertLessThan(leading - gutter.bounds.maxX, 12,
                    "Fixed gutter must not create another column of text padding")
            }
            editor.showsLineNumbers = false
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertNil(editor.gutterView)
            XCTAssertEqual(scroll.frame.minX, 0, accuracy: 0.5)
            editor.showsLineNumbers = true
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(editor.textContainerInset.width, 0, accuracy: 0.5)
            XCTAssertEqual(scroll.frame.minX,
                           try XCTUnwrap(editor.gutterView).preferredWidth, accuracy: 1)
        }
    }

    func testSourceGutterRemainsOutsideHorizontallyScrollableText() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        let source = String(repeating:
            String(repeating: "0123456789 abcdefghijklmnopqrstuvwxyz ", count: 50) + "\n",
            count: 50)
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: false, isFocused: false
        ))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 460, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        let gutter = try XCTUnwrap(editor.gutterView)
        XCTAssertEqual(editor.textContainerInset.width, 0, accuracy: 0.5,
                       "The scrollable text must not carry the fixed gutter as its own padding")
        XCTAssertTrue(gutter.superview === scroll.superview,
                      "The gutter must be a sibling of the scrolling document")
        XCTAssertEqual(scroll.frame.minX, gutter.frame.maxX, accuracy: 0.5)
        let fixedGutterFrame = gutter.frame
        let clip = scroll.contentView
        let glyphOrigin = NSPoint(x: editor.textContainerOrigin.x
            + (editor.textContainer?.lineFragmentPadding ?? 0), y: 0)
        let beforeX = editor.convert(glyphOrigin, to: scroll).x
        for x in [25.0, 80.0, 0.0] {
            clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
            XCTAssertEqual(gutter.frame, fixedGutterFrame,
                           "Horizontal scrolling must not move the fixed gutter")
            XCTAssertEqual(clip.bounds.minX, x, accuracy: 0.5)
            let currentX = editor.convert(glyphOrigin, to: scroll).x
            XCTAssertEqual(currentX, beforeX - x, accuracy: 1,
                           "Only text should move, with no hidden gutter-width scroll offset")
        }
        let negative = clip.constrainBoundsRect(NSRect(
            origin: NSPoint(x: -35, y: 0), size: clip.bounds.size
        ))
        XCTAssertEqual(negative.minX, 0, accuracy: 0.5,
                       "The horizontal scroll range must not reveal space before the document")
        clip.scroll(to: NSPoint(x: 25, y: 0))
        scroll.reflectScrolledClipView(clip)
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let x0 = Int((gutter.preferredWidth + 2) * scale)
        let x1 = min(bitmap.pixelsWide, Int((gutter.preferredWidth + 35) * scale))
        let background = try XCTUnwrap(EditorPalette.theme(dark: false)
            .background.usingColorSpace(.deviceRGB))
        let visible = (0..<bitmap.pixelsHigh).reduce(0) { total, y in
            total + (x0..<x1).filter { x in
                guard let pixel = bitmap.colorAt(x: x, y: y)?
                    .usingColorSpace(.deviceRGB) else { return false }
                return max(abs(pixel.redComponent - background.redComponent),
                           abs(pixel.greenComponent - background.greenComponent),
                           abs(pixel.blueComponent - background.blueComponent)) > 0.3
            }.count
        }
        XCTAssertGreaterThan(visible, 80,
                             "A real horizontal scroll must paint text beside the fixed gutter")
        clip.scroll(to: NSPoint(x: 25, y: 180))
        scroll.reflectScrolledClipView(clip)
        XCTAssertEqual(file.editorState.scrollY ?? -1, clip.bounds.minY, accuracy: 0.5,
                       "Vertical scrolling must reach the coordinator that refreshes the gutter")
        XCTAssertEqual(gutter.frame, fixedGutterFrame,
                       "Vertical scrolling must not move or resize the gutter")
        XCTAssertEqual(editor.textContainerInset.width, 0, accuracy: 0.5)
        XCTAssertEqual(editor.string, source)
    }

    func testWrappingAndUnwrappedLongUnicodeLinesKeepRealCharacterHitTargets() async throws {
        let line = "中文👋" + String(repeating: "ABcd", count: 180) + "終"
        let source = String(repeating: "short\n", count: 15) + line + "\nend"
        let target = (source as NSString).range(of: "終").location
        for wraps in [false, true] {
            let (window, scroll, editor) = mount(source, width: 360, wraps: wraps)
            defer { window.close() }
            editor.showsLineNumbers = true
            editor.configureWrapping(wraps, viewportWidth: 360)
            try await reveal(NSRange(location: target, length: 1), in: editor)
            let rect = editor.firstRect(forCharacterRange: NSRange(location: target, length: 1),
                                        actualRange: nil)
            let manager = editor.nativeContentManager
            let position = manager.location(manager.documentRange.location, offsetBy: target)
            let fragment = position.flatMap { editor.nativeLayoutManager.textLayoutFragment(for: $0) }
            let local = position.flatMap { location in
                fragment.map { manager.offset(from: $0.rangeInElement.location, to: location) }
            }
            let line = fragment?.textLineFragments.first {
                guard let local else { return false }
                return local >= $0.characterRange.location
                    && local < NSMaxRange($0.characterRange)
            }
            XCTAssertTrue(rect.width > 0 && rect.height > 0,
                          "Glyph rect for wraps=\(wraps): screen=\(rect), editor=\(editor.frame), clip=\(scroll.contentView.bounds), textContainer=\(String(describing: editor.textContainer?.size)), used=\(editor.nativeLayoutManager.usageBoundsForTextContainer), fragment=\(String(describing: fragment?.layoutFragmentFrame)), local=\(String(describing: local)), line=\(String(describing: line?.typographicBounds)), lineRange=\(String(describing: line?.characterRange))")
            let windowPoint = try XCTUnwrap(editor.window).convertPoint(
                fromScreen: NSPoint(x: rect.midX, y: rect.midY)
            )
            let localPoint = editor.convert(windowPoint, from: nil)
            XCTAssertEqual(editor.characterHit(atWindowPoint: windowPoint), target,
                           "An actual glyph must map to the source character, not its trailing caret")
            let blank = editor.convert(NSPoint(x: -5, y: localPoint.y), to: nil)
            XCTAssertNil(editor.characterHit(atWindowPoint: blank))
            // NSTextInputClient takes a screen-space point, not a local view point.
            let hit = editor.characterIndex(for: NSPoint(x: rect.midX, y: rect.midY))
            XCTAssertNotEqual(hit, NSNotFound, "Native TextKit 2 must map the actual glyph to a character; wraps=\(wraps), rect=\(rect), editor=\(editor.frame), clip=\(scroll.contentView.bounds)")
            if hit != NSNotFound {
                XCTAssertLessThanOrEqual(abs(hit - target), 1,
                    "Long Unicode line must preserve native reverse hit testing")
            }
            if wraps {
                let visible = scroll.contentView.bounds
                XCTAssertGreaterThanOrEqual(localPoint.x, visible.minX)
                XCTAssertLessThanOrEqual(localPoint.x, visible.maxX + 2,
                                         "Wrapped final glyph must fit inside the viewport")
                XCTAssertGreaterThanOrEqual(localPoint.y, visible.minY - 2,
                                             "Wrapped final glyph must be visible above the clip")
                XCTAssertLessThanOrEqual(localPoint.y, visible.maxY + 2,
                                         "Wrapped final glyph must be visible below the clip")
            } else {
                XCTAssertGreaterThan(scroll.documentView?.frame.width ?? 0, scroll.frame.width,
                                     "Long unwrapped line must remain horizontally reachable")
            }
        }
    }

    func testWrappedUnicodeTailReallyScrollsIntoShortViewport() async throws {
        let line = "中文👋" + String(repeating: "ABcd", count: 180) + "終"
        let source = String(repeating: "short\n", count: 15) + line + "\nend"
        let target = (source as NSString).range(of: "終").location
        let (window, scroll, editor) = mount(source, width: 360, wraps: true,
                                             viewportHeight: 300)
        defer { window.close() }
        editor.showsLineNumbers = true
        editor.configureWrapping(true, viewportWidth: 360)
        try await reveal(NSRange(location: target, length: 1), in: editor)
        let rect = editor.firstRect(forCharacterRange: NSRange(location: target, length: 1),
                                    actualRange: nil)
        XCTAssertTrue(rect.width > 0 && rect.height > 0,
                      "Short viewport must expose glyph: clip=\(scroll.contentView.bounds), doc=\(editor.frame), used=\(editor.nativeLayoutManager.usageBoundsForTextContainer)")
        let windowPoint = try XCTUnwrap(editor.window).convertPoint(
            fromScreen: NSPoint(x: rect.midX, y: rect.midY))
        let localPoint = editor.convert(windowPoint, from: nil)
        XCTAssertTrue(scroll.contentView.bounds.contains(localPoint),
                      "The final wrapped character must be visible in a short viewport")
        let hit = editor.characterIndex(for: NSPoint(x: rect.midX, y: rect.midY))
        XCTAssertNotEqual(hit, NSNotFound)
        if hit != NSNotFound { XCTAssertLessThanOrEqual(abs(hit - target), 1) }
    }

    func testRealSVGUnwrappedPathRowsPaintInWideAndNarrowPanes() throws {
        let asset = realSVGURL
        let source = try String(contentsOf: asset, encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        XCTAssertTrue((32...39).allSatisfy { lines[$0 - 1].count > 1_000 },
                      "Use the original SVG's eight consecutive extremely long paths")

        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        for width in [1_200.0, 600.0] {
            let (window, scroll, editor) = mount(
                source, font: font, width: width, wraps: false, viewportHeight: 850,
                appearance: .aqua
            )
            defer { window.close() }
            editor.showsLineNumbers = true
            editor.backgroundColor = .white
            editor.textColor = .black
            window.contentView?.layoutSubtreeIfNeeded()
            scroll.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            try assertSVGPathsPaint(in: XCTUnwrap(window.contentView), editor: editor,
                                    paneWidth: width)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testMountedSVGStillPaintsEachPathAfterDockLikeResizes() async throws {
        let asset = realSVGURL
        let source = try String(contentsOf: asset, encoding: .utf8)
        let file = FileTab(path: asset.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: font, palette: .theme(dark: false),
            wrapLines: false, isFocused: false
        ))
        let window = NSWindow(
            contentRect: NSRect(x: -1000, y: -1000, width: 1200, height: 850),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        XCTAssertTrue(editor.truncatesLongLines, "Initial mounted frame must clip before asynchronous geometry updates")
        let path33 = (source as NSString).range(of: "<path d=\"M 458.00").location
        XCTAssertNotEqual(path33, NSNotFound)

        for width in [1200.0, 600.0, 320.0, 1200.0, 600.0] {
            window.setContentSize(NSSize(width: width, height: 850))
            host.layoutSubtreeIfNeeded()
            scroll.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            scroll.layoutSubtreeIfNeeded()
            editor.setSelectedRange(NSRange(location: path33 + 12, length: 6))
            window.displayIfNeeded()

            try assertSVGPathsPaint(in: host, editor: editor, paneWidth: width)
            XCTAssertTrue(scroll.documentView === editor)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testRealSVGVeryLongPathsHaveReachableGlyphsWithAndWithoutWrapping() async throws {
        let asset = realSVGURL
        let source = try String(contentsOf: asset, encoding: .utf8)
        let index = NativeTextLineIndex(source as NSString)
        for wraps in [false, true] {
            let (window, scroll, editor) = mount(
                source, width: 480, wraps: wraps, viewportHeight: 350
            )
            defer { window.close() }
            for row in [31, 37, 32, 39, 34, 36, 31] {
                let start = index.offset(atLine: row - 1)
                let end = index.offset(atLine: row)
                let targets = wraps
                    ? [start + 8, (start + end) / 2, end - 3, start + 8]
                    : [start + 8, min(start + 500, end - 3), start + 8]
                for target in targets {
                    try await reveal(NSRange(location: target, length: 1), in: editor)
                    let rect = editor.firstRect(
                        forCharacterRange: NSRange(location: target, length: 1), actualRange: nil
                    )
                    XCTAssertGreaterThan(rect.width, 0)
                    XCTAssertGreaterThan(rect.height, 0)
                    let point = editor.convert(
                        try XCTUnwrap(editor.window).convertPoint(fromScreen: NSPoint(
                            x: rect.midX, y: rect.midY
                        )), from: nil
                    )
                    XCTAssertTrue(
                        scroll.contentView.bounds.insetBy(dx: -5, dy: -5).contains(point),
                        "SVG line \(row), offset \(target), wraps=\(wraps): glyph \(rect) "
                        + "is not in clip \(scroll.contentView.bounds)"
                    )
                }
            }
            XCTAssertEqual(editor.string, source)
        }
    }

    func testNativeTruncationKeepsRealSVGPathsSingleLineAndAllBytes() throws {
        let asset = realSVGURL
        let source = try String(contentsOf: asset, encoding: .utf8)
        let (window, scroll, editor) = mount(source, width: 480, wraps: false)
        defer { window.close() }

        scroll.layoutSubtreeIfNeeded()
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12288, accuracy: 1)
        XCTAssertEqual(editor.textContainer?.size.width ?? 0, editor.frame.width, accuracy: 1)
        let index = NativeTextLineIndex(source as NSString)
        let layout = editor.nativeLayoutManager
        let manager = editor.nativeContentManager
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(
            for: try XCTUnwrap(editor.font)
        ))
        for row in [31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41] {
            let offset = index.offset(atLine: row - 1)
            let position = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: offset))
            layout.ensureLayout(for: try XCTUnwrap(NSTextRange(
                NSRange(location: offset, length: 1), in: manager
            )))
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: position))
            XCTAssertEqual(fragment.textLineFragments.count, 1,
                "An unwrapped SVG path must remain one visual row when truncated")
            XCTAssertEqual(fragment.layoutFragmentFrame.height, lineHeight, accuracy: 1)
        }
        let tail = NSRange(location: index.offset(atLine: 33) - 80, length: 50)
        editor.setSelectedRange(tail)
        XCTAssertEqual(editor.selectedRange(), tail)
        XCTAssertEqual(editor.textStorage?.attributedSubstring(from: tail).string,
                       (source as NSString).substring(with: tail))
        XCTAssertEqual(editor.string, source, "Display truncation cannot change the document")

        editor.configureWrapping(true, viewportWidth: 480)
        XCTAssertFalse(editor.truncatesLongLines)
        let offset = index.offset(atLine: 32)
        let location = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: offset))
        layout.ensureLayout(for: try XCTUnwrap(NSTextRange(
            NSRange(location: offset, length: 1), in: manager
        )))
        XCTAssertGreaterThan(try XCTUnwrap(layout.textLayoutFragment(for: location))
            .textLineFragments.count, 1, "Word wrap must recover the complete SVG path")
        editor.configureWrapping(false, viewportWidth: 480)
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.string, source)
    }

    func testTruncatedLongLineSupportsHiddenTextEditsUndoAndDocumentReplacement() throws {
        let full = String(repeating: "0123456789", count: 2_300) + "\nshort\n"
        let (window, scroll, editor) = mount(full, width: 480, wraps: false)
        defer { window.close() }
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12288, accuracy: 1)

        let hidden = NSRange(location: 17_000, length: 4)
        editor.setSelectedRange(hidden)
        XCTAssertEqual(editor.selectedRange(), hidden)
        XCTAssertEqual(editor.textStorage?.attributedSubstring(from: hidden).string, "0123")
        editor.insertText("ABCD", replacementRange: hidden)
        XCTAssertEqual((editor.string as NSString)
            .substring(with: hidden), "ABCD")
        XCTAssertTrue(editor.truncatesLongLines)
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, full, "Undo must recover hidden content, not only visible glyphs")

        editor.breakUndoCoalescing()
        editor.insertText("tiny\n", replacementRange: NSRange(location: 0, length: 23_001))
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, scroll.contentView.bounds.width, accuracy: 1)
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, full)
        XCTAssertTrue(editor.truncatesLongLines)

        editor.string = "short\n"
        editor.configureWrapping(false, viewportWidth: 480)
        XCTAssertFalse(editor.truncatesLongLines)
        editor.string = full
        editor.configureWrapping(false, viewportWidth: 480)
        XCTAssertTrue(editor.truncatesLongLines)

        let originalStyle = NSMutableParagraphStyle()
        originalStyle.minimumLineHeight = 22
        originalStyle.maximumLineHeight = 22
        try XCTUnwrap(editor.textStorage).setAttributedString(NSAttributedString(string: full, attributes: [
            .font: try XCTUnwrap(editor.font), .paragraphStyle: originalStyle
        ]))
        editor.configureWrapping(false, viewportWidth: 480)
        let applied = try XCTUnwrap(editor.textStorage?.attribute(
            .paragraphStyle, at: 0, effectiveRange: nil
        ) as? NSParagraphStyle)
        XCTAssertEqual(applied.lineBreakMode, .byTruncatingTail)
        XCTAssertEqual(applied.maximumLineHeight, 22)
        XCTAssertEqual(editor.string, full)
    }

    func testTruncatedTextKeepsOneVisualRowAfterNewlineInsertion() throws {
        let prefix = String(repeating: "a", count: 2_200)
        let suffix = String(repeating: "b", count: 2_200)
        let (window, _, editor) = mount(prefix, width: 480, wraps: false)
        defer { window.close() }
        XCTAssertTrue(editor.truncatesLongLines)
        editor.insertText("\n" + suffix, replacementRange: NSRange(location: prefix.utf16.count, length: 0))
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.string, prefix + "\n" + suffix)
        let manager = editor.nativeContentManager
        let layout = editor.nativeLayoutManager
        let location = try XCTUnwrap(manager.location(
            manager.documentRange.location, offsetBy: prefix.utf16.count + 1
        ))
        layout.ensureLayout(for: try XCTUnwrap(NSTextRange(
            NSRange(location: prefix.utf16.count + 1, length: 1), in: manager
        )))
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: location))
        XCTAssertEqual(fragment.textLineFragments.count, 1)
    }

    func testLongLineWidthModesReactImmediatelyWithoutChangingDataOrRowGeometry() throws {
        let source = String(repeating: "M1234,5678 ", count: 600) + "\nnext\n"
        let (window, scroll, editor) = mount(source, width: 480)
        defer { window.close() }
        let expectedNaturalWidth = CGFloat(600 * 11) *
            (editor.font?.maximumAdvancement.width ?? 0) + 10
        let rowHeight = ceil(NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(editor.font)))
        for mode in LongLineDisplayWidth.allCases {
            editor.longLineDisplayWidth = mode
            editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
            scroll.layoutSubtreeIfNeeded()
            let limit = mode == .showAll ? CGFloat(LongLineDisplayWidth.expanded.rawValue)
                : CGFloat(mode.rawValue)
            let expected = min(limit, expectedNaturalWidth)
            XCTAssertEqual(editor.frame.width, expected, accuracy: 20, "\(mode)")
            XCTAssertEqual(editor.textContainer?.size.width ?? 0, editor.frame.width, accuracy: 1)
            XCTAssertEqual(editor.truncatesLongLines, mode != .showAll && expectedNaturalWidth > CGFloat(mode.rawValue), "\(mode)")
            let first = try XCTUnwrap(editor.textStorage?.attribute(.paragraphStyle, at: 0,
                effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(first.lineBreakMode,
                           editor.truncatesLongLines ? .byTruncatingTail : .byWordWrapping)
            let layout = editor.nativeLayoutManager
            layout.ensureLayout(for: try XCTUnwrap(NSTextRange(
                NSRange(location: 0, length: 1), in: editor.nativeContentManager
            )))
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: layout.documentRange.location))
            if mode == .showAll {
                XCTAssertGreaterThan(fragment.textLineFragments.count, 1)
                XCTAssertGreaterThan(fragment.layoutFragmentFrame.height, rowHeight)
                XCTAssertTrue(editor.wrapsLines)
            } else {
                XCTAssertEqual(fragment.textLineFragments.count, 1, "\(mode)")
                XCTAssertEqual(fragment.layoutFragmentFrame.height, rowHeight, accuracy: 1)
            }
            XCTAssertEqual(editor.string, source)
        }
        editor.longLineDisplayWidth = .compact
        editor.configureWrapping(true, viewportWidth: 480)
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, scroll.contentView.bounds.width, accuracy: 1)
        editor.configureWrapping(false, viewportWidth: 480)
        XCTAssertTrue(editor.truncatesLongLines)
        editor.setSelectedRange(NSRange(location: 3_000, length: 6))
        editor.insertText("UPDATE", replacementRange: editor.selectedRange())
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, source)
    }

    func testFullLineModeShowsRealSVGAndCanRestoreDefaultOnSameNativeView() async throws {
        let asset = realSVGURL
        let source = try String(contentsOf: asset, encoding: .utf8)
        let file = FileTab(path: asset.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: font, palette: .theme(dark: false),
            wrapLines: false, longLineDisplayWidth: .showAll, isFocused: false
        ))
        let window = NSWindow(contentRect: NSRect(x: -1000, y: -1000, width: 1200, height: 850),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 24_576, accuracy: 1)
        let pathOffset = (source as NSString).range(of: "<path d=\"M 741.00").location
        XCTAssertNotEqual(pathOffset, NSNotFound)
        let range = try XCTUnwrap(NSTextRange(
            NSRange(location: pathOffset, length: 1), in: editor.nativeContentManager
        ))
        let layout = editor.nativeLayoutManager
        layout.ensureLayout(for: range)
        let paragraph = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        XCTAssertGreaterThan(paragraph.textLineFragments.count, 1,
                             "Full display must wrap the long SVG path instead of dropping it")
        let lastPath = (source as NSString).range(of: "<path d=\"M 458.00")
        XCTAssertNotEqual(lastPath.location, NSNotFound)
        try await reveal(NSRange(location: lastPath.location + 3, length: 4), in: editor)
        host.rootView = SourceTextEditor(
            file: file, font: font, palette: .theme(dark: false),
            wrapLines: false, longLineDisplayWidth: .standard, isFocused: false
        )
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(scroll.documentView === editor)
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12_288, accuracy: 1)
        XCTAssertEqual(editor.string, source)
        try assertSVGPathsPaint(in: host, editor: editor, paneWidth: 1200)
    }

    func testFullDisplayNavigatesDeepIntoWrappedVeryLongLineWithoutLosingSource() async throws {
        let line = String(repeating: "abcdefghij", count: 10_000)
        let source = line + "\nlast\n"
        let (window, scroll, editor) = mount(source, width: 480, viewportHeight: 270)
        defer { window.close() }
        editor.longLineDisplayWidth = .showAll
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 24_576, accuracy: 1)
        XCTAssertEqual(editor.textContainer?.size.width ?? 0, editor.frame.width, accuracy: 1)
        let target = NSRange(location: line.utf16.count - 25, length: 8)
        try await reveal(target, in: editor)
        let glyph = editor.firstRect(forCharacterRange: target, actualRange: nil)
        XCTAssertGreaterThan(glyph.width, 0)
        XCTAssertGreaterThan(glyph.height, 0)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0,
                             "Full display must navigate to a distant wrapped continuation")
        let screenBounds = try XCTUnwrap(editor.window).convertToScreen(
            scroll.convert(scroll.bounds, to: nil)
        )
        XCTAssertTrue(screenBounds.insetBy(dx: -8, dy: -8).intersects(glyph),
                      "The distant target must actually be visible: \(glyph), \(screenBounds)")
        XCTAssertEqual(editor.textStorage?.attributedSubstring(from: target).string,
                       (source as NSString).substring(with: target))
        XCTAssertEqual(editor.string, source)
        editor.longLineDisplayWidth = .standard
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12_288, accuracy: 1)
        XCTAssertEqual(editor.string, source)
    }

    func testFullDisplayMixedUnicodeTabsAndCRLFKeepSourceAndLogicalLineNumbers() throws {
        let line = String(repeating: "\t中文👋👩‍💻🙂0123456789", count: 2_500)
        let source = line + "\r\nsecond\n"
        let (window, scroll, editor) = mount(source, width: 440, viewportHeight: 240)
        defer { window.close() }
        editor.longLineDisplayWidth = .showAll
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertTrue(editor.wrapsLines)
        XCTAssertEqual(editor.frame.width, 24_576, accuracy: 1)
        XCTAssertEqual(editor.string, source)
        let layout = editor.nativeLayoutManager
        layout.ensureLayout(for: try XCTUnwrap(NSTextRange(
            NSRange(location: 0, length: 1), in: editor.nativeContentManager
        )))
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: layout.documentRange.location))
        XCTAssertGreaterThan(fragment.textLineFragments.count, 1)
        let offset = (source as NSString).range(of: "second").location
        XCTAssertNotEqual(offset, NSNotFound)
        XCTAssertEqual(editor.lineNumber(atUTF16Offset: offset), 2)
        editor.longLineDisplayWidth = .compact
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.string, source)
        editor.longLineDisplayWidth = .showAll
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(editor.lineNumber(atUTF16Offset: offset), 2)
    }

    func testFullDisplayMegabyteLineStillKeepsFullTextAndRestoresBoundedMode() async throws {
        let source = String(repeating: "0123456789", count: 100_000) + "\nend"
        let (window, scroll, editor) = mount(source, width: 480, viewportHeight: 290)
        defer { window.close() }
        XCTAssertTrue(editor.truncatesLongLines)
        editor.longLineDisplayWidth = .showAll
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 24_576, accuracy: 1)
        XCTAssertEqual(editor.textContainer?.size.width ?? 0, editor.frame.width, accuracy: 1)
        let target = NSRange(location: 900_000, length: 5)
        try await reveal(target, in: editor)
        let first = editor.firstRect(forCharacterRange: target, actualRange: nil)
        XCTAssertGreaterThan(first.width, 0)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        XCTAssertEqual(editor.textStorage?.attributedSubstring(from: target).string, "01234")
        editor.longLineDisplayWidth = .standard
        editor.configureWrapping(false, viewportWidth: 480)
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12_288, accuracy: 1)
        XCTAssertEqual(editor.string, source)
    }

    func testMegabyteUnwrappedLineDoesNotAllocateUnboundedDocumentWidth() throws {
        let source = String(repeating: "M123.45,678.90 ", count: 75_000)
        let (window, scroll, editor) = mount(source, width: 480, wraps: false,
                                              viewportHeight: 280)
        defer { window.close() }
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12288, accuracy: 1)
        XCTAssertEqual(editor.textContainer?.size.width ?? 0, editor.frame.width, accuracy: 1)
        let layout = editor.nativeLayoutManager
        layout.ensureLayout(for: layout.documentRange)
        let fragment = try XCTUnwrap(layout.textLayoutFragment(
            for: layout.documentRange.location
        ))
        XCTAssertEqual(fragment.textLineFragments.count, 1)
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(scroll.contentView.bounds.width, 480, accuracy: 1)
    }

    func testMountedSourceEditorActuallyPaintsVisibleTextInBothAppearances() async throws {
        for (ext, dark) in [("txt", true), ("txt", false), ("swift", true), ("swift", false)] {
            for count in [2, 10_000] {
                let path = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "." + ext)
                let source = String(repeating: "let visibleText = \"中文 123\"\n", count: count)
                try Data(source.utf8).write(to: path)
                defer { try? FileManager.default.removeItem(at: path) }
                let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                                   workspaceIdentity: nil)
                try await file.waitForText()
                let host = NSHostingView(rootView: SourceTextEditor(
                    file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                    palette: .theme(dark: dark), wrapLines: false, isFocused: false
                ))
                let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 840, height: 650),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                window.orderFront(nil)
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView
                                           as? NativeCodeTextView)
                XCTAssertEqual(editor.string, source)
                let gutter = try XCTUnwrap(editor.gutterView)
                let firstFragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(
                    for: editor.nativeLayoutManager.documentRange.location
                ))
                let firstGlyph = editor.convert(NSPoint(
                    x: firstFragment.layoutFragmentFrame.minX + editor.textContainerInset.width,
                    y: firstFragment.layoutFragmentFrame.minY
                ), to: gutter)
                XCTAssertGreaterThanOrEqual(firstGlyph.x, gutter.bounds.maxX - 1,
                    "Source \(ext), \(count) lines, dark=\(dark): gutter must never cover initial glyph")
                window.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
                let x0 = Int(80 * scale)
                let x1 = min(bitmap.pixelsWide, Int(380 * scale))
                let y1 = min(bitmap.pixelsHigh, Int(75 * scale))
                let background = try XCTUnwrap(EditorPalette.theme(dark: dark)
                    .background.usingColorSpace(.deviceRGB))
                let visiblePixels = (0..<y1).reduce(0) { total, y in
                    total + (x0..<x1).filter { x in
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                        else { return false }
                        return max(abs(color.redComponent - background.redComponent),
                                   abs(color.greenComponent - background.greenComponent),
                                   abs(color.blueComponent - background.blueComponent)) > 0.3
                    }.count
                }
                XCTAssertGreaterThan(visiblePixels, 30,
                                     "Source \(ext), \(count) lines, dark=\(dark): the real window must paint glyphs, not only expose AX text")
            }
        }
    }

    func testAvailableEditorFontsKeepUsableGeometry() async throws {
        let source = (0..<382).map { "let item\($0) = 1 // " + String(repeating: "wide", count: $0 % 43) }
            .joined(separator: "\n")
        for font in TerminalFont.selectableFamilies()
            .map({ TerminalFont.resolve(family: $0, size: 13) }) + [TerminalFont.editor()] {
            let (window, scroll, editor) = mount(source, font: font)
            defer { window.close() }
            for offset in [0, source.utf16.count / 4, source.utf16.count / 2,
                           3 * source.utf16.count / 4, source.utf16.count - 1, 0] {
                try await reveal(NSRange(location: offset, length: 1), in: editor)
                XCTAssertTrue(scroll.contentView.bounds.minY.isFinite)
                XCTAssertEqual(editor.string, source)
            }
        }
    }

    func testVariableHeightUndoDeleteAllAndRestore() async throws {
        let source = (0..<1_000).map { $0 % 3 == 0 ? "" :
            "let value = 1 // " + String(repeating: "wide", count: $0 % 43)
        }.joined(separator: "\n")
        let (window, scroll, editor) = mount(source)
        defer { window.close() }
        editor.allowsUndo = true
        editor.insertText(NSAttributedString(
            string: "tall\n", attributes: [.font: NSFont.systemFont(ofSize: 32)]), replacementRange: NSRange(location: 0, length: 0))
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, source)
        try await reveal(NSRange(location: source.utf16.count - 1, length: 1), in: editor)
        editor.insertText("x", replacementRange: NSRange(location: 0, length: source.utf16.count))
        XCTAssertEqual(editor.string, "x")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, source)
        XCTAssertGreaterThanOrEqual(editor.frame.height, scroll.contentView.bounds.height)
    }

    func testSourceRestoresScrollSelectionAndResizesWithoutRecreatingDocument() async throws {
        let settings = AppSettings.shared
        let previousWrapMode = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = previousWrapMode }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let text = String(repeating: "let value = 1 // " + String(repeating: "wide", count: 40) + "\n",
                          count: 1_000)
        try Data(text.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.editorState.scrollY = 5_000
        let host = NSHostingView(rootView: SourceTextEditor(file: file, font: TerminalFont.editor(),
            palette: .theme(dark: true), wrapLines: false, isFocused: false))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(scroll.contentView.bounds.minY, 5_000, accuracy: 2,
                       "Initial restoration: editor=\(editor.frame), clip=\(scroll.contentView.bounds), state=\(String(describing: file.editorState.scrollY)), selected=\(editor.selectedRange())")
        for size in [NSSize(width: 280, height: 300), NSSize(width: 900, height: 700),
                     NSSize(width: 900, height: 600)] {
            window.setContentSize(size)
            host.layoutSubtreeIfNeeded()
            scroll.layoutSubtreeIfNeeded()
            XCTAssertTrue(file.editorView === scroll)
            XCTAssertTrue(scroll.documentView === editor)
        }
        for wraps in [true, false, true, false] {
            host.rootView = SourceTextEditor(file: file, font: TerminalFont.editor(),
                palette: .theme(dark: true), wrapLines: wraps, isFocused: false)
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(scroll.documentView === editor)
            XCTAssertEqual(editor.wrapsLines, wraps)
        }
    }

    func testGeometryConfigurationBoundaries() throws {
        for source in ["", "\r\n", "a\u{2028}b\u{2029}c", "中文👋\n", String(repeating: "W", count: 250)] {
            let (window, scroll, editor) = mount(source, width: 280)
            defer { window.close() }
            XCTAssertEqual(editor.nativeContentManager.length, source.utf16.count)
            XCTAssertTrue(editor.textContainer?.widthTracksTextView == true)
            XCTAssertEqual(editor.frame.width, editor.textContainer?.size.width ?? -1, accuracy: 1)
            XCTAssertGreaterThanOrEqual(editor.frame.width, scroll.contentView.bounds.width - 1)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testScrollingPreservesVisibleTextAndSelection() async throws {
        let text = String(repeating: "line 中文👋 text\n", count: 10_000)
        let (window, scroll, editor) = mount(text)
        defer { window.close() }
        for offset in [0, text.utf16.count / 2, text.utf16.count - 1, 0] {
            try await reveal(NSRange(location: offset, length: 0), in: editor)
            XCTAssertTrue(scroll.contentView.bounds.minY.isFinite)
            XCTAssertEqual(editor.string, text)
        }
    }

    func testVariableLengthUnwrappedCodeKeepsLongLineVisible() async throws {
        let source = "short\n" + String(repeating: "W", count: 250) + "z\ntrailing\n"
        let (window, scroll, editor) = mount(source)
        defer { window.close() }
        let offset = ("short\n" + String(repeating: "W", count: 250)).utf16.count
        try await reveal(NSRange(location: offset, length: 1), in: editor)
        XCTAssertGreaterThan(editor.frame.width, scroll.contentView.bounds.width)
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
        let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1),
                                              in: editor.nativeContentManager))
        let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: range.location))
        XCTAssertEqual(fragment.textLineFragments.count, 1)
    }

    func testSourceGeometryAndEditCosts() async throws {
        for rows in [382, 1_000, 10_000, 100_000] {
            let source = String(repeating: "let value = 42 // 中文 👋\n", count: rows)
            let (window, _, editor) = mount(source)
            defer { window.close() }
            for offset in [0, source.utf16.count / 2, source.utf16.count - 1] {
                try await reveal(NSRange(location: offset, length: 1), in: editor)
            }
            var costs = [Double]()
            for _ in 0..<30 {
                let before = CFAbsoluteTimeGetCurrent()
                editor.insertText("x", replacementRange: NSRange(location: 0, length: 0))
                costs.append((CFAbsoluteTimeGetCurrent() - before) * 1000)
                editor.insertText("", replacementRange: NSRange(location: 0, length: 1))
                XCTAssertEqual(editor.string, source)
            }
            costs.sort()
            print("NATIVE_SOURCE rows=\(rows) insertMedian=\(costs[15]) insertP95=\(costs[28])")
            XCTAssertLessThanOrEqual(costs[15], 16)
            XCTAssertLessThanOrEqual(costs[28], 32)
        }
    }

    func testUnwrappedDocumentGeometryAcrossNewViewports() async throws {
        let source = String(repeating: "let abc = \"中文👋\";\n", count: 10_000)
        let (window, scroll, editor) = mount(source)
        defer { window.close() }
        for width: CGFloat in [900, 280, 1_200, 650] {
            scroll.setFrameSize(NSSize(width: width, height: 600))
            editor.configureWrapping(false, viewportWidth: width)
            scroll.layoutSubtreeIfNeeded()
            XCTAssertEqual(editor.frame.width, editor.textContainer?.size.width ?? -1, accuracy: 1)
            for offset in [0, source.utf16.count / 2, source.utf16.count - 1] {
                try await reveal(NSRange(location: offset, length: 1), in: editor)
            }
        }
    }

    func testLongDocumentRevealsForwardAndReverseTargets() async throws {
        let prefix = "# Test\n\n```swift\n"
        let line = "// 中文 👋\nstruct Item { let name = \"value\" }\n"
        let source = prefix + String(repeating: line, count: 4096) + "```\n"
        let (window, _, editor) = mount(source)
        defer { window.close() }
        for batch in 0..<2 {
            for iteration in 0..<30 {
                let row = batch == 0 ? iteration * 4095 / 29 : (29 - iteration) * 4095 / 29
                try await reveal(NSRange(location: prefix.utf16.count + row * line.utf16.count,
                                         length: 2), in: editor)
            }
        }
        XCTAssertEqual(editor.string, source)
    }

    func testFourSizesWrappingAndThreeInputPositionsKeepDataAndLatency() async throws {
        let line = "let message = \"中文 👋\" // long readable code\n"
        for rows in [382, 1_000, 10_000, 100_000] {
            let source = String(repeating: line, count: rows)
            let originalLength = source.utf16.count
            for wraps in [false, true] {
                let (window, _, editor) = mount(source, width: wraps ? 280 : 820, wraps: wraps)
                defer { window.close() }
                let positions = [
                    ("head", 0),
                    ("middle", (rows / 2) * line.utf16.count),
                    ("tail", originalLength),
                ]
                for (position, offset) in positions {
                    try await reveal(NSRange(location: offset, length: 0), in: editor)
                    var costs: [Double] = []
                    for _ in 0..<30 {
                        let started = CFAbsoluteTimeGetCurrent()
                        editor.insertText("X", replacementRange: NSRange(location: offset, length: 0))
                        costs.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                        XCTAssertEqual((editor.string as NSString).substring(
                            with: NSRange(location: offset, length: 1)), "X")
                        editor.insertText("", replacementRange: NSRange(location: offset, length: 1))
                        XCTAssertEqual(editor.string.utf16.count, originalLength)
                    }
                    XCTAssertEqual(editor.string, source,
                                   "No text loss after \(rows) rows, \(wraps), \(position)")
                    costs.sort()
                    let median = costs[15]
                    let p95 = costs[28]
                    let worst = costs[29]
                    print("T5_INPUT rows=\(rows) wraps=\(wraps) position=\(position) count=30 median=\(median) p95=\(p95) worst=\(worst)")
                    if rows == 100_000 {
                        XCTAssertLessThanOrEqual(median, 16,
                            "100k native editor must retain its agreed median latency budget")
                        XCTAssertLessThanOrEqual(p95, 32,
                            "100k native editor must retain its agreed p95 latency budget")
                    }
                }
                XCTAssertEqual(editor.string, source)
            }
        }
    }

    func testNativeFixedPitchDigitVariantsKeepExactComplexUnicodeAndTabWidth() throws {
        let examples = (0..<300).map { index in
            "number \(index) = 中文👋\t// Arabic مرحبا café é 👨‍👩‍👧‍👦 \(index * 3)"
        } + [
            "2️⃣ 123 \t👩🏽‍💻 ６７８",
            "مرحبا 123\t中文👋 456",
            "किताब\t123 👨‍👩‍👧‍👦",
            "0123456789\t\t中文",
            "tail 1\t2\t3",
        ]
        for font in [
            NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            NSFont.monospacedSystemFont(ofSize: 24, weight: .regular),
            NSFont.systemFont(ofSize: 13),
        ] {
            let style = NSParagraphStyle.default.mutableCopy() as! NSMutableParagraphStyle
            style.defaultTabInterval = NativeCodeTextView.tabInterval
            let normal: [NSAttributedString.Key: Any] = [.font: font]
            let tabs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
            let maximum = examples.map { line in
                (line as NSString).size(withAttributes: line.contains("\t") ? tabs : normal).width
            }.max() ?? 0
            let (window, scroll, editor) = mount(
                examples.joined(separator: "\n"), font: font, width: 420)
            defer { window.close() }
            let padding = (editor.textContainer?.lineFragmentPadding ?? 5) * 2
            XCTAssertEqual(editor.frame.width, max(scroll.contentView.bounds.width,
                                                   ceil(maximum + padding)), accuracy: 1,
                "Cached digit variants must equal the real whole-line CoreText measurement")
        }
    }

    func testColdUnwrappedHundredThousandUniqueUnicodeLineWidthsProfile() throws {
        let source = (0..<100_000).map {
            "line \($0) = \"中文👋\"\t// different content \($0)\r\n"
        }.joined() + String(repeating: "中文👋\t", count: 80)
        var costs: [Double] = []
        for trial in 0..<30 {
            let started = CFAbsoluteTimeGetCurrent()
            let (window, scroll, editor) = mount(source, width: 820, wraps: false)
            costs.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
            XCTAssertEqual(editor.string.utf16.count, source.utf16.count)
            XCTAssertGreaterThan(editor.frame.width, scroll.contentView.bounds.width + 100,
                "The distant Unicode/tab line must retain real horizontal reach, run=\(trial)")
            window.close()
        }
        costs.sort()
        print("P2_WIDTH_COLD_UNIQUE rows=100000 runs=30 median_ms=\(costs[15]) p95_ms=\(costs[28]) max_ms=\(costs[29])")
        XCTAssertTrue(costs.allSatisfy { $0.isFinite && $0 > 0 })
    }

    func testColdUnwrappedDistinctUnicodeRowsDoNotDependOnNumericCache() throws {
        let source = (0..<100_000).map { row -> String in
            let first = String(UnicodeScalar(0x4E00 + row % 20_000)!)
            let second = String(UnicodeScalar(0x4E00 + row / 20_000)!)
            return "语言\(second)\(first)👋\t// 不同的文字\r\n"
        }.joined() + String(repeating: "👋中文\t", count: 80)
        var costs: [Double] = []
        for run in 0..<3 {
            let started = CFAbsoluteTimeGetCurrent()
            let (window, scroll, editor) = mount(source, width: 820, wraps: false)
            costs.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
            XCTAssertEqual(editor.string, source)
            XCTAssertGreaterThan(editor.frame.width, scroll.contentView.bounds.width + 100,
                                 "The distant long Unicode line must be reachable: \(run)")
            window.close()
        }
        costs.sort()
        print("P2_WIDTH_UNIQUE_NONNUMERIC rows=100000 runs=3 median_ms=\(costs[1]) max_ms=\(costs[2])")
        XCTAssertTrue(costs.allSatisfy { $0.isFinite && $0 > 0 })
    }

    func testUnwrappedDocumentWidthFitsActualTextWithoutPhantomHorizontalScroll() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let candidates = [
            "short file\n",
            String(repeating: "ASCII only ", count: 6) + "\n",
            String(repeating: "中文 👋 ", count: 7) + "\n",
            "\tstart\nsecond line\r\n",
            "end\n\n",
            ""
        ]
        for text in candidates {
            let (window, scroll, editor) = mount(text, font: font, width: 720)
            defer { window.close() }
            scroll.layoutSubtreeIfNeeded()
            let visible = scroll.contentView.bounds
            XCTAssertEqual(editor.frame.width, visible.width, accuracy: 1,
                "No phantom horizontal range for content fitting in 720 pt: \(text.prefix(30))")
            let constrained = scroll.contentView.constrainBoundsRect(NSRect(
                x: 500, y: visible.minY, width: visible.width, height: visible.height
            ))
            XCTAssertEqual(constrained.minX, 0, accuracy: 1,
                "The viewport must not scroll horizontally beyond visible short text")
        }
    }

    func testUnwrappedDocumentWidthPreservesRealLongUnicodeAndTabContent() throws {
        let samples = [
            String(repeating: "a", count: 400),
            String(repeating: "中文 👋", count: 100),
            String(repeating: "\tX", count: 120)
        ]
        for text in samples {
            let (window, scroll, editor) = mount(text, width: 420)
            defer { window.close() }
            scroll.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(editor.frame.width, scroll.contentView.bounds.width + 100,
                "Real oversized text must remain horizontally scrollable")
            XCTAssertEqual(editor.textContainer?.size.width ?? -1, editor.frame.width, accuracy: 1)
            editor.nativeLayoutManager.ensureLayout(for: editor.nativeLayoutManager.documentRange)
            let fragment = editor.nativeLayoutManager.textLayoutFragment(
                for: editor.nativeLayoutManager.documentRange.location
            )
            XCTAssertEqual(fragment?.textLineFragments.count, 1,
                "Unwrapped line must not wrap: source=\(text.prefix(20)), width=\(editor.frame.width), "
                + "nativeUsed=\(editor.nativeLayoutManager.usageBoundsForTextContainer)")
        }
    }

    func testUnwrappedWidthReactsToResizeFontAndUnicodeEdits() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let wide = String(repeating: "中文👋", count: 14) + "\n"
        let short = "short\n"
        let (window, scroll, editor) = mount(wide + short, font: font, width: 420)
        defer { window.close() }
        scroll.layoutSubtreeIfNeeded()
        let original = editor.frame.width
        XCTAssertGreaterThan(original, 420)

        editor.insertText("", replacementRange: NSRange(location: 0, length: wide.utf16.count))
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.frame.width, scroll.contentView.bounds.width, accuracy: 1,
                       "Deleting the actual widest Unicode line must remove all horizontal scroll")

        editor.undoManager?.undo()
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.string, wide + short)
        XCTAssertEqual(editor.frame.width, original, accuracy: 1)

        scroll.frame.size.width = 1_500
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.frame.width, scroll.contentView.bounds.width, accuracy: 1,
                       "Widening the viewport past the rendered line width must remove scrolling")

        scroll.frame.size.width = 420
        editor.configureWrapping(false, viewportWidth: 420)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(editor.frame.width, scroll.contentView.bounds.width)

        editor.font = .monospacedSystemFont(ofSize: 24, weight: .regular)
        editor.configureWrapping(false, viewportWidth: 420)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(editor.frame.width, original * 1.5,
                             "Changing the font must invalidate the measured line widths")

        editor.configureWrapping(true, viewportWidth: 420)
        editor.insertText("", replacementRange: NSRange(location: 0, length: wide.utf16.count))
        editor.configureWrapping(false, viewportWidth: 420)
        XCTAssertEqual(editor.frame.width, 420, accuracy: 1,
                       "Edits while wrapped must not reuse stale measured line widths")
        editor.undoManager?.undo()
        editor.configureWrapping(false, viewportWidth: 420)
        XCTAssertGreaterThan(editor.frame.width, original * 1.5)
    }

    func testUnwrappedVariableWidthFontDoesNotReserveFixedPitchEstimate() {
        let font = NSFont.systemFont(ofSize: 13)
        let text = String(repeating: "illl ", count: 22) + "\n"
        let (window, scroll, editor) = mount(text, font: font, width: 720)
        defer { window.close() }
        XCTAssertEqual(editor.frame.width, scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertEqual(editor.textContainer?.size.width ?? -1, editor.frame.width, accuracy: 1)
    }

    func testDeletingLongestUnwrappedLineRestoresHorizontalExtent() async throws {
        let long = "let veryLong = \"" + String(repeating: "a", count: 2_000) + "\"\n"
        let short = "let value = \"中文 👋\"\n"
        let (window, scroll, editor) = mount(long + long + short, width: 500)
        defer { window.close() }
        editor.allowsUndo = true
        let originalWidth = editor.frame.width
        XCTAssertGreaterThan(originalWidth, 5_000)

        editor.insertText("", replacementRange: NSRange(location: 0, length: long.utf16.count))
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.frame.width, originalWidth, accuracy: 1,
                       "Removing one of two widest lines must keep the remaining width")
        editor.insertText("", replacementRange: NSRange(location: 0, length: long.utf16.count))
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.string, short)
        XCTAssertLessThan(editor.frame.width, originalWidth / 3,
            "Removing the widest line must not leave a stale horizontal scroll range")
        XCTAssertEqual(editor.frame.width, editor.textContainer?.size.width ?? -1, accuracy: 1)
        try await reveal(NSRange(location: short.utf16.count - 1, length: 1), in: editor)

        editor.undoManager?.undo()
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.string, long + long + short)
        XCTAssertEqual(editor.frame.width, originalWidth, accuracy: 1)
        XCTAssertEqual(editor.frame.width, editor.textContainer?.size.width ?? -1, accuracy: 1)
    }

    func testColdAndWarmScrollbarGeometryAcrossFourFileSizes() async throws {
        let line = "let value = \"中文 👋\" // fixed row\n"
        for rows in [382, 1_000, 10_000, 100_000] {
            let document = String(repeating: line, count: rows)
            let (window, scroll, editor) = mount(document, width: 820, wraps: false)
            defer { window.close() }
            var heightSamples: [CGFloat] = []
            var knobSamples: [CGFloat] = []
            var offsets: [CGFloat] = []
            let visits = [0, rows/4, rows/10, rows/4, 0, rows/2,
                          rows*3/4, rows-1, rows/2, 0, rows*3/4,
                          rows/10, rows-1, rows/4, rows/2, rows/10, 0]
            for row in visits {
                let location = row * line.utf16.count
                try await reveal(NSRange(location: location, length: 1), in: editor)
                scroll.layoutSubtreeIfNeeded()
                let height = editor.frame.height
                let knob = scroll.verticalScroller?.knobProportion ?? .nan
                heightSamples.append(height)
                knobSamples.append(knob)
                offsets.append(scroll.contentView.bounds.minY)
                XCTAssertTrue(height.isFinite && height >= scroll.contentView.bounds.height)
                XCTAssertTrue(knob.isFinite && knob >= 0 && knob <= 1)
                XCTAssertTrue(offsets.last!.isFinite)
                XCTAssertEqual(editor.string.utf16.count, document.utf16.count)
            }
            let swing = (heightSamples.max() ?? 0) - (heightSamples.min() ?? 0)
            let knobSwing = (knobSamples.max() ?? 0) - (knobSamples.min() ?? 0)
            XCTAssertLessThanOrEqual(swing, 1,
                "A fixed-height document must not change its scroll height during cold/warm jumps")
            XCTAssertLessThanOrEqual(knobSwing, 0.00000001,
                "A fixed-height document must not change the scrollbar thumb ratio")
            print("T5_SCROLLER rows=\(rows) visits=\(visits.count) heightSwing=\(swing) knobSwing=\(knobSwing) minY=\(offsets.min() ?? -1) maxY=\(offsets.max() ?? -1)")
        }
    }

    func testShortAndFixedRowDocumentsKeepEndAndBeginningVisible() async throws {
        for source in ["short\n中文 👋\n", String(repeating: "row 中文 👋\n", count: 1_000)] {
            let (window, scroll, editor) = mount(source)
            defer { window.close() }
            for offset in [source.utf16.count, source.utf16.count / 2, 0, source.utf16.count] {
                try await reveal(NSRange(location: offset, length: 0), in: editor)
            }
            XCTAssertGreaterThanOrEqual(editor.frame.height, scroll.contentView.bounds.height)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testPreloadedTextKitStorageRetainsEditsAcrossRealViewRemount() throws {
        let initial = "head 中文 👋\r\nsecond\n"
        let storage = NSTextContentStorage()
        let source = NSTextStorage(string: initial)
        storage.textStorage = source
        let editor = NativeCodeTextView(contentStorage: storage)
        XCTAssertTrue(editor.textStorage === source)
        XCTAssertEqual(editor.string, initial)
        XCTAssertEqual(editor.lineNumber(atUTF16Offset: (initial as NSString).range(of: "second").location), 2)
        editor.showsLineNumbers = true

        let firstScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 740, height: 480))
        firstScroll.documentView = editor
        editor.configureWrapping(false, viewportWidth: 740)
        let firstWindow = NSWindow(contentRect: firstScroll.frame, styleMask: [.titled],
                                   backing: .buffered, defer: false)
        firstWindow.isReleasedWhenClosed = false
        firstWindow.contentView = firstScroll
        firstWindow.orderFront(nil)
        firstScroll.layoutSubtreeIfNeeded()
        XCTAssertTrue(firstWindow.makeFirstResponder(editor))
        editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertEqual(source.string, "X" + initial)
        XCTAssertEqual(editor.nativeContentManager.length, ("X" + initial).utf16.count)
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        editor.undoManager?.undo()
        XCTAssertEqual(source.string, initial)

        firstScroll.documentView = nil
        firstWindow.close()
        // The backing storage remains authoritative while its view is unmounted.
        source.replaceCharacters(in: NSRange(location: 0, length: 0), with: "before ")
        XCTAssertEqual(source.string, "before " + initial)
        let secondScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 680, height: 460))
        secondScroll.documentView = editor
        let secondWindow = NSWindow(contentRect: secondScroll.frame, styleMask: [.titled],
                                    backing: .buffered, defer: false)
        secondWindow.isReleasedWhenClosed = false
        defer { secondWindow.close() }
        secondWindow.contentView = secondScroll
        secondWindow.orderFront(nil)
        editor.configureWrapping(true, viewportWidth: 680)
        secondScroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.string, source.string)
        editor.insertText("Y", replacementRange: NSRange(location: source.length, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertTrue(source.string.hasSuffix("Y"))
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "before " + initial)
    }
}

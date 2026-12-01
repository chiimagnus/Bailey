import CryptoKit
import Foundation
import SwiftTreeSitter
import TreeSitter
import TreeSitterClient
import TreeSitterResource
import XCTest
@testable import Bailey

/// Test-only comparison of the same grammar/runtime through the current snapshot reader,
/// a continuous independent C input, and a borrowed-buffer callback.
@MainActor
final class SyntaxParserBaselineTests: XCTestCase {
    private let clock = ContinuousClock()

    func testEveryBundledGrammarHasTheSameStructureAndViewportCaptures() async throws {
        let fixtures: [(String, String)] = [
            ("sh", "# 中文\nvalue='世界 👋'\nprintf '%s' \"$value\"\n"),
            ("c", "#include <stdio.h>\nint main(void) { puts(\"世界 👋\"); return 42; }\n"),
            ("cpp", "#include <string>\nstd::string value() { return \"世界 👋\"; }\n"),
            ("cs", "class Item { public string Name() { return \"世界 👋\"; } }\n"),
            ("css", "/* 中文 👋 */\n.item { color: blue; margin: 42px; }\n"),
            ("go", "package main\nfunc greet() string { return \"世界 👋\" }\n"),
            ("html", "<style>.item{color:blue}</style><script>const value = 42;</script><p>世界 👋</p>\n"),
            ("java", "class Item { static String name() { return \"世界 👋\"; } }\n"),
            ("js", "const value = \"世界 👋\";\nfunction greet() { return value; }\n"),
            ("json", "{\"name\":\"世界 👋 e\u{301}\",\"value\":42,\"visible\":true}\n"),
            ("md", "# 世界 👋\r\n\r\n" + "\u{60}\u{60}\u{60}swift\r\nlet value = 42\r\n\u{60}\u{60}\u{60}\r\n"),
            ("php", "<?php\nfunction greet() { return \"世界 👋\"; }\n?>\n<p>Outside PHP</p>\n"),
            ("py", "def greet():\n    value = \"世界 👋\"\n    return value\n"),
            ("rb", "def greet\n  value = '世界 👋'\n  return value\nend\n"),
            ("rs", "fn greet() -> &'static str { \"世界 👋\" }\n"),
            ("swift", "func greet() -> String { /* 世界 👋 */ return \"e\u{301}\" }\n"),
            ("sql", "-- 中文 👋\nSELECT '世界' AS greeting FROM messages;\n"),
            ("toml", "[item]\nname = \"世界 👋\"\nvalue = 42\n"),
            ("ts", "type ID = number;\nconst value: ID = 42; // 中文 👋\n"),
            ("yaml", "item:\n  label: \"世界 👋\"\n  score: 42\n"),
            ("tsx", "const Page = () => <main title=\"世界 👋\">{42}</main>;\n"),
        ]
        let repeatCount = ProcessInfo.processInfo.environment["BAILEY_SYNTAX_BASELINE"] == "1" ? 30 : 1
        var grammars = Set<SyntaxLanguage>()
        for (suffix, text) in fixtures {
            let language = try XCTUnwrap(SyntaxHighlighting.language(for: "bench.\(suffix)"))
            XCTAssertTrue(grammars.insert(language).inserted)
            try measure(text, id: suffix, language: language, count: repeatCount, incremental: true)
        }
        XCTAssertEqual(grammars, Set(TreeSitterLanguage.allCases.map(SyntaxLanguage.bundled) + [.tsx]))
    }

    func testFileAndFenceAliasesUseTheirExactGrammar() {
        // Independent spellings served by Bailey; no resource preparation or
        // mutation of the shared process cache just to test a name lookup.
        let supported: [(SyntaxLanguage, String, String)] = [
            (.bundled(.bash), "sh bash zsh ksh", "shell shellscript shell-script"),
            (.bundled(.c), "c h", ""),
            (.bundled(.cpp), "cc cpp cxx c++ hpp hh hxx h++", "cplusplus"),
            (.bundled(.csharp), "cs", "csharp c#"),
            (.bundled(.css), "css", ""),
            (.bundled(.go), "go", "golang"),
            (.bundled(.html), "html htm xhtml", ""),
            (.bundled(.java), "java", ""),
            (.bundled(.javascript), "js mjs cjs jsx", "javascript node javascriptreact"),
            (.bundled(.json), "json jsonc json5", ""),
            (.bundled(.markdown), "md markdown mdown mkd mdx", "markdown"),
            (.bundled(.php), "php phtml", ""),
            (.bundled(.python), "py pyi pyw", "python"),
            (.bundled(.ruby), "rb rake gemspec", "ruby"),
            (.bundled(.rust), "rs", "rust"),
            (.bundled(.swift), "swift", ""),
            (.bundled(.sql), "sql", ""),
            (.bundled(.toml), "toml", ""),
            (.bundled(.typescript), "ts mts cts", "typescript"),
            (.bundled(.yaml), "yaml yml", ""),
            (.tsx, "tsx", "typescriptreact"),
        ]
        XCTAssertEqual(Set(supported.map { $0.0 }), Set(TreeSitterLanguage.allCases.map(SyntaxLanguage.bundled) + [.tsx]))
        var extensions = Set<String>()
        var aliases = Set<String>()
        for (language, suffixes, otherFenceNames) in supported {
            for suffix in suffixes.split(separator: " ").map(String.init) {
                XCTAssertTrue(extensions.insert(suffix).inserted)
                for spelling in [suffix, suffix.uppercased()] {
                    XCTAssertEqual(SyntaxHighlighting.language(for: "/合成项目/测试.\(spelling)"), language, spelling)
                    XCTAssertEqual(SyntaxHighlighting.language(forInjectionName: spelling), language, spelling)
                }
            }
            for alias in otherFenceNames.split(separator: " ").map(String.init) {
                XCTAssertTrue(aliases.insert(alias).inserted)
                for spelling in [alias, alias.uppercased()] {
                    XCTAssertEqual(SyntaxHighlighting.language(forInjectionName: spelling), language, spelling)
                }
            }
        }
        let names: [(TreeSitterLanguage, [String])] = [
            (.bash, [".bashrc", ".bash_profile", ".profile", ".zshrc", ".zprofile", ".zshenv"]),
            (.ruby, ["Gemfile", "Rakefile", "Podfile", "Brewfile"]),
        ]
        for (grammar, paths) in names {
            for name in paths {
                for spelling in [name, name.uppercased()] {
                    XCTAssertEqual(SyntaxHighlighting.language(for: "/合成项目/\(spelling)"), .bundled(grammar))
                    XCTAssertNil(SyntaxHighlighting.language(forInjectionName: spelling))
                }
            }
        }
        for name in ["README", "Editor.txt", "source.swift.bak", "difference.diff", ""] {
            XCTAssertNil(SyntaxHighlighting.language(for: name))
        }
        for name in ["", "text", "diff", "markdown_inline", "unknown-grammar"] {
            XCTAssertNil(SyntaxHighlighting.language(forInjectionName: name))
        }
        print("SYNTAX_ROUTE_COVERAGE grammars=\(supported.count) extensions=\(extensions.count) names=\(names.reduce(0) { $0 + $1.1.count }) extra_fence_aliases=\(aliases.count)")
    }

    func testSnapshotReaderUsesExactOffsetsAndRetainsUnchangedTextAcrossEdit() throws {
        let prefix = String(repeating: "x", count: 1023)
        var text = prefix + "👋e\u{301}\r\n" + String(repeating: "中文👩🏽‍💻", count: 3_000) + "EOF"
        let expected = try XCTUnwrap(text.data(using: .utf16LittleEndian))
        let old = Parser.utf16SnapshotReader(for: text)
        let offsets = [expected.count - 1, 2_048, 0, 2_049, 2_047, 13_827,
                       expected.count - 2, 78, expected.count / 2, 2_046]
        for offset in offsets {
            let read = try XCTUnwrap(old(offset, .zero))
            XCTAssertFalse(read.isEmpty)
            XCTAssertLessThanOrEqual(read.count, expected.count - offset)
            XCTAssertTrue(expected.dropFirst(offset).starts(with: read), "byte offset \(offset)")
        }
        XCTAssertNil(old(-1, .zero))
        XCTAssertNil(old(expected.count, .zero))
        XCTAssertNil(old(expected.count + 200, .zero))

        // Put a high surrogate exactly at an 8 KiB chunk tail.
        let edge = String(repeating: "x", count: 4_095) + "👋\r\nEOF"
        let edgeReader = Parser.utf16SnapshotReader(for: edge)
        let edgePrefix = try XCTUnwrap(edgeReader(0, .zero))
        let edgeExpected = try XCTUnwrap(edge.data(using: .utf16LittleEndian))
        XCTAssertEqual(edgePrefix.count, 8_194)
        XCTAssertEqual(edgePrefix, edgeExpected.prefix(edgePrefix.count))

        var readAll = Data()
        while let part = old(readAll.count, .zero) {
            XCTAssertFalse(part.isEmpty)
            guard !part.isEmpty else { break }
            readAll.append(part)
            XCTAssertLessThanOrEqual(readAll.count, expected.count)
            guard readAll.count <= expected.count else { break }
        }
        XCTAssertEqual(readAll, expected, "Stop at real EOF; do not truncate or duplicate Unicode")
        text.replaceSubrange(text.startIndex..<text.index(after: text.startIndex), with: "a")
        let edited = Parser.utf16SnapshotReader(for: text)
        let changed = try XCTUnwrap(text.data(using: .utf16LittleEndian))
        let oldFirst = try XCTUnwrap(old(0, .zero))
        let newFirst = try XCTUnwrap(edited(0, .zero))
        XCTAssertEqual(oldFirst, expected.prefix(oldFirst.count))
        XCTAssertEqual(newFirst, changed.prefix(newFirst.count))
        XCTAssertNotEqual(oldFirst, newFirst)
        XCTAssertEqual(old(expected.count / 2, .zero), edited(expected.count / 2, .zero))
    }

    func testCompareLockedParserInputsAtRealCapacities() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_SYNTAX_BASELINE"] == "1" else {
            throw XCTSkip("Set BAILEY_SYNTAX_BASELINE=1 for isolated parser throughput measurements")
        }
        let swift = try XCTUnwrap(SyntaxHighlighting.language(for: "bench.swift"))
        let markdown = try XCTUnwrap(SyntaxHighlighting.language(for: "bench.md"))
        let units = "func value() -> Int { let n = 42; return n } // 中文 👋 e\u{301}\r\n"
        for rows in [382, 1_000, 10_000, 100_000] {
            let source = String(repeating: units, count: rows)
            if rows == 382 { XCTAssertLessThanOrEqual(source.utf8.count, 64 << 10) }
            try measure(source, id: "swift-\(rows)-rows", language: swift,
                        count: rows == 100_000 ? 1 : 30, incremental: true)
            if rows == 1_000 || rows == 10_000 {
                try measureMergedEdits(source, line: units, rows: rows, language: swift)
            }
        }
        let fenced = "# Title 中文 👋\n\n\u{60}\u{60}\u{60}swift\nlet n = 42 // 中文\n\u{60}\u{60}\u{60}\n\n"
        try measure(String(repeating: fenced, count: 60), id: "markdown-fences",
                    language: markdown, count: 30, incremental: true)
        for size in [256 << 10, 1 << 20, 8 << 20, 16 << 20, 32 << 20] {
            let unit = "text中文👋e\u{301}"
            let prefix = "let a = 42 /*"
            let suffix = "*/"
            let count = (size - prefix.utf8.count - suffix.utf8.count) / unit.utf8.count
            let tail = size - prefix.utf8.count - suffix.utf8.count - count * unit.utf8.count
            let text = prefix + String(repeating: unit, count: count) + String(repeating: "x", count: tail) + suffix
            XCTAssertEqual(text.utf8.count, size)
            try measure(text, id: "swift-long-line-\(size)", language: swift, count: 1, incremental: true)
        }
    }

    private func measure(_ text: String, id: String, language: SyntaxLanguage, count: Int,
                         incremental: Bool) throws {
        let grammar = language.parser
        let parserStart = clock.now
        let c = try XCTUnwrap(ts_parser_new())
        let parserCreate = ms(parserStart)
        defer { ts_parser_delete(c) }
        let made = clock.now
        XCTAssertTrue(ts_parser_set_language(c, grammar))
        let setLanguage = ms(made)
        let utf16Start = clock.now
        let bytes = try XCTUnwrap(text.data(using: .utf16LittleEndian))
        let prepareUTF16 = ms(utf16Start)
        let indexStart = clock.now
        let index = NativeTextLineIndex(gitLF: text)
        let indexMS = ms(indexStart)
        let resources = clock.now
        let highlightData = try XCTUnwrap(HighlightQueryCache.bundledData(for: language, kind: .highlights))
        let injectionData = HighlightQueryCache.bundledData(for: language, kind: .injections)
        let resourcesMS = ms(resources)
        let compile = clock.now
        let query = try XCTUnwrap(SyntaxLanguage.compileQuery(
            grammarIndex: XCTUnwrap(language.grammarIndex), data: highlightData))
        let injections = try injectionData.map {
            try XCTUnwrap(SyntaxLanguage.compileQuery(grammarIndex: XCTUnwrap(language.grammarIndex), data: $0))
        }
        let compileMS = ms(compile)
        let open = Parser()
        try open.setLanguage(grammar)
        let reader = Parser.utf16SnapshotReader(for: text)
        let original = text as NSString
        let location = min(original.length, original.range(of: "\n").location == NSNotFound
                           ? 4 : original.range(of: "\n").location + 1)
        let coordinates = try XCTUnwrap(index.utf16Coordinate(at: location))
        let point = Point(row: coordinates.row, column: coordinates.byteColumn)
        let inserted = " "
        let edit = InputEdit(startByte: location * 2, oldEndByte: location * 2,
                             newEndByte: (location + 1) * 2, startPoint: point,
                             oldEndPoint: point, newEndPoint: Point(row: point.row, column: point.column + 2))
        let edited = original.replacingCharacters(in: NSRange(location: location, length: 0), with: inserted)
        let editedReader = Parser.utf16SnapshotReader(for: edited)
        let editedOracle = try XCTUnwrap(open.parse(edited))
        let continuousOracle = try XCTUnwrap(open.parse(text))
        let utf8Count = text.utf8.count
        print("SYNTAX_INPUT \(id) bytes=\(utf8Count) utf16Bytes=\(bytes.count) abi=\(ts_language_abi_version(grammar)) sha256=\(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()) querySHA256=\(SHA256.hash(data: highlightData).map { String(format: "%02x", $0) }.joined()) parserCreateMS=\(parserCreate) langMS=\(setLanguage) utf16MS=\(prepareUTF16) pointIndexMS=\(indexMS) resourceMS=\(resourcesMS) compilerMS=\(compileMS)")
        var childQueries: [Int: SwiftTreeSitter.Query] = [:]
        for attempt in 0..<count {
            try autoreleasepool {
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                let cpuBefore = cpuMS(usage)
                // Each full parse starts without an old tree; process, grammar and OS caches are warm.
                let directStart = clock.now
                let direct = try bytes.withUnsafeBytes { buffer in
                    try XCTUnwrap(ts_parser_parse_string_encoding(c, nil, buffer.baseAddress?.assumingMemoryBound(to: CChar.self),
                                                                  UInt32(buffer.count), TSInputEncodingUTF16LE))
                }
                let continuousMS = ms(directStart)
                defer { ts_tree_delete(direct) }
                var borrowed = ReadCounts()
                let bufferStart = clock.now
                let stable = try bytes.withUnsafeBytes { buffer in
                    var input = BorrowedInput(base: buffer.baseAddress?.assumingMemoryBound(to: CChar.self),
                                              byteCount: UInt32(buffer.count))
                    return try withUnsafeMutablePointer(to: &input) { pointer in
                        let source = TSInput(payload: UnsafeMutableRawPointer(pointer), read: Self.readBorrowed,
                                             encoding: TSInputEncodingUTF16LE, decode: nil)
                        let tree = try XCTUnwrap(ts_parser_parse(c, nil, source))
                        borrowed = pointer.pointee.counts
                        return tree
                    }
                }
                let stableMS = ms(bufferStart)
                defer { ts_tree_delete(stable) }
                var shipped = ReadCounts()
                let readerStart = clock.now
                let wrapper = try XCTUnwrap(open.parse(tree: nil as Tree?) { byte, point in
                    let data = reader(byte, point)
                    shipped.count(data)
                    return data
                })
                let readerMS = ms(readerStart)
                var delta = ReadCounts()
                var editMS = 0.0
                var updatedMS = 0.0
                var rangesMS = 0.0
                var changedRangeCount = 0
                var incrementalTree: MutableTree?
                if incremental {
                    let editStart = clock.now
                    wrapper.edit(edit)
                    editMS = ms(editStart)
                    let updateStart = clock.now
                    let next = try XCTUnwrap(open.parse(tree: wrapper) { byte, point in
                        let data = editedReader(byte, point)
                        delta.count(data)
                        return data
                    })
                    updatedMS = ms(updateStart)
                    let rangesStart = clock.now
                    changedRangeCount = wrapper.changedRanges(from: next).count
                    rangesMS = ms(rangesStart)
                    incrementalTree = next
                }
                getrusage(RUSAGE_SELF, &usage)
                let cpu = cpuMS(usage) - cpuBefore
                if attempt == 0 {
                    let expected = try XCTUnwrap(continuousOracle.rootNode)
                    XCTAssertTrue(matching(ts_tree_root_node(direct), expected), "\(id) continuous UTF-16")
                    XCTAssertTrue(matching(ts_tree_root_node(stable), expected), "\(id) borrowed UTF-16")
                    if let incrementalTree {
                        let correct = try XCTUnwrap(editedOracle.rootNode)
                        XCTAssertTrue(matching(try XCTUnwrap(incrementalTree.rootNode), correct), "\(id) incremental structure")
                    }
                    let fresh = try XCTUnwrap(open.parse(tree: nil as Tree?, readBlock: reader))
                    XCTAssertTrue(matching(try XCTUnwrap(fresh.rootNode), expected), "\(id) shipped readBlock")
                    let captures = captureWork(query, injections: injections, text: text, tree: fresh, childQueries: &childQueries)
                    let reference = captureWork(query, injections: injections, text: text, tree: continuousOracle, childQueries: &childQueries)
                    XCTAssertEqual(captures.result, reference.result, "\(id) viewport capture ranges/order")
                    if id == "swift" {
                        let truncated = try XCTUnwrap(open.parse("func greet() -> String {")?.rootNode)
                        XCTAssertFalse(matching(truncated, expected), "A matching language is not a complete matching tree")
                        XCTAssertTrue(captures.result.contains("keyword.function@0:4"))
                    }
                    if id == "md" {
                        XCTAssertTrue(captures.result.contains { $0.hasPrefix("swift.keyword") },
                                      "The Markdown benchmark must include a genuine nested Swift capture")
                    }
                    if id == "html" {
                        XCTAssertTrue(captures.result.contains { $0.hasPrefix("javascript.keyword") },
                                      "The HTML benchmark must include genuine nested JavaScript")
                        XCTAssertTrue(captures.result.contains { $0.hasPrefix("css.") })
                    }
                    if let incrementalTree {
                        let updated = captureWork(query, injections: injections, text: edited, tree: incrementalTree, childQueries: &childQueries)
                        let correct = captureWork(query, injections: injections, text: edited, tree: editedOracle, childQueries: &childQueries)
                        XCTAssertEqual(updated.result, correct.result, "\(id) incremental captures")
                    }
                }
                let work = captureWork(query, injections: injections, text: text, tree: continuousOracle, childQueries: &childQueries)
                print("SYNTAX_SAMPLE \(id) run=\(attempt) contiguous=\(continuousMS) contiguousMiBS=\(Double(utf8Count) / 1024 / 1024 / (continuousMS / 1_000)) borrowed=\(stableMS) snapshotReader=\(readerMS) snapshotCallbacks=\(shipped.calls) snapshotBridgeAllocations=\(shipped.nonempty) snapshotBridgeCopiedBytes=\(shipped.bytes) borrowedCalls=\(borrowed.calls) borrowedReadBytes=\(borrowed.bytes) edit=\(editMS) incremental=\(updatedMS) incrementalCallbacks=\(delta.calls) incrementalBridgeCopiedBytes=\(delta.bytes) changedRanges=\(changedRangeCount) rangeMS=\(rangesMS) matching=\(work.matchMS) predicateAndCaptures=\(work.capturesMS) injection=\(work.injectionMS) captures=\(work.result.count) parseCPU=\(cpu) processPeakRSS=\(usage.ru_maxrss)")
            }
        }
    }

    private func measureMergedEdits(_ text: String, line: String, rows: Int, language: SyntaxLanguage) throws {
        let parser = Parser()
        try parser.setLanguage(language.parser)
        let lineLength = line.utf16.count
        let literal = (line as NSString).range(of: "42").location
        let old = try XCTUnwrap(parser.parse(text))
        let buffer = NSMutableString(string: text)
        let before = clock.now
        for row in [0, rows / 4, rows / 2, rows - 1] {
            let offset = row * lineLength + literal
            let start = Point(row: row, column: literal * 2)
            let end = Point(row: row, column: (literal + 2) * 2)
            old.edit(InputEdit(startByte: offset * 2, oldEndByte: (offset + 2) * 2,
                               newEndByte: (offset + 2) * 2, startPoint: start,
                               oldEndPoint: end, newEndPoint: end))
            buffer.replaceCharacters(in: NSRange(location: offset, length: 2), with: "n2")
        }
        let merging = ms(before)
        let changed = buffer as String
        let read = Parser.utf16SnapshotReader(for: changed)
        var counts = ReadCounts()
        let start = clock.now
        let result = try XCTUnwrap(parser.parse(tree: old) { offset, point in
            let chunk = read(offset, point)
            counts.count(chunk)
            return chunk
        })
        let parsing = ms(start)
        let reference = try XCTUnwrap(parser.parse(changed))
        XCTAssertTrue(matching(try XCTUnwrap(result.rootNode), try XCTUnwrap(reference.rootNode)))
        print("SYNTAX_BATCH rows=\(rows) edits=4 prepareMS=\(merging) incrementalMS=\(parsing) snapshotCallbacks=\(counts.calls) snapshotBridgeCopiedBytes=\(counts.bytes) changedRanges=\(old.changedRanges(from: result).count)")
    }

    private struct ReadCounts {
        var calls = 0, nonempty = 0, bytes = 0
        mutating func count(_ data: Data?) {
            calls += 1
            if let data, !data.isEmpty { nonempty += 1; bytes += data.count }
        }
    }

    private struct BorrowedInput {
        let base: UnsafePointer<CChar>?
        let byteCount: UInt32
        var counts = ReadCounts()
    }

    private nonisolated static let readBorrowed: @convention(c) (UnsafeMutableRawPointer?, UInt32, TSPoint,
        UnsafeMutablePointer<UInt32>?) -> UnsafePointer<CChar>? = { payload, offset, _, size in
        guard let payload, let size else { return nil }
        let input = payload.assumingMemoryBound(to: BorrowedInput.self)
        input.pointee.counts.calls += 1
        guard offset < input.pointee.byteCount, let base = input.pointee.base else { size.pointee = 0; return nil }
        size.pointee = min(2048, input.pointee.byteCount - offset)
        input.pointee.counts.nonempty += 1
        input.pointee.counts.bytes += Int(size.pointee)
        return base.advanced(by: Int(offset))
    }

    private func matching(_ a: SwiftTreeSitter.Node, _ b: SwiftTreeSitter.Node) -> Bool {
        let a = a.treeCursor, b = b.treeCursor
        while let left = a.currentNode, let right = b.currentNode {
            guard left.symbol == right.symbol, left.nodeType == right.nodeType, left.byteRange == right.byteRange,
                  left.pointRange == right.pointRange, left.isNamed == right.isNamed, left.isExtra == right.isExtra,
                  left.isMissing == right.isMissing, left.hasError == right.hasError,
                  left.childCount == right.childCount, a.currentFieldId == b.currentFieldId else { return false }
            if a.goToFirstChild() { guard b.goToFirstChild() else { return false }; continue }
            while !a.gotoNextSibling() {
                guard !b.gotoNextSibling() else { return false }
                if !a.gotoParent() { return !b.gotoParent() }
                guard b.gotoParent() else { return false }
            }
            guard b.gotoNextSibling() else { return false }
        }
        return false
    }

    private func matching(_ raw: TSNode, _ reference: SwiftTreeSitter.Node) -> Bool {
        var a = ts_tree_cursor_new(raw)
        defer { ts_tree_cursor_delete(&a) }
        let b = reference.treeCursor
        while let right = b.currentNode {
            let node = ts_tree_cursor_current_node(&a)
            let lo = ts_node_start_point(node), hi = ts_node_end_point(node)
            guard Int(ts_node_symbol(node)) == right.symbol,
                  String(cString: ts_node_type(node)) == right.nodeType,
                  ts_node_start_byte(node) == right.byteRange.lowerBound, ts_node_end_byte(node) == right.byteRange.upperBound,
                  lo.row == right.pointRange.lowerBound.row, lo.column == right.pointRange.lowerBound.column,
                  hi.row == right.pointRange.upperBound.row, hi.column == right.pointRange.upperBound.column,
                  ts_node_is_named(node) == right.isNamed, ts_node_is_extra(node) == right.isExtra,
                  ts_node_is_missing(node) == right.isMissing, ts_node_has_error(node) == right.hasError,
                  Int(ts_node_child_count(node)) == right.childCount,
                  Int(ts_tree_cursor_current_field_id(&a)) == b.currentFieldId else { return false }
            if ts_tree_cursor_goto_first_child(&a) { guard b.goToFirstChild() else { return false }; continue }
            while !ts_tree_cursor_goto_next_sibling(&a) {
                guard !b.gotoNextSibling() else { return false }
                if !ts_tree_cursor_goto_parent(&a) { return !b.gotoParent() }
                guard b.gotoParent() else { return false }
            }
            guard b.gotoNextSibling() else { return false }
        }
        return false
    }

    private func captureWork(_ query: SwiftTreeSitter.Query, injections: SwiftTreeSitter.Query?,
                             text: String, tree: MutableTree, childQueries: inout [Int: SwiftTreeSitter.Query])
        -> (result: [String], matchMS: Double, capturesMS: Double, injectionMS: Double) {
        let visible = NSRange(location: 0, length: min(2048, text.utf16.count))
        let context = SwiftTreeSitter.Predicate.Context(string: text)
        let matchStart = clock.now
        let raw = query.execute(in: tree)
        raw.setRange(visible)
        while raw.nextMatch() != nil {}
        let matchMS = ms(matchStart)
        let captureStart = clock.now
        let resolved = query.execute(in: tree)
        resolved.setRange(visible)
        let highlights = resolved.resolve(with: context).highlights()
        let capturesMS = ms(captureStart)
        let injectionStart = clock.now
        var embedded: [String] = []
        if let injections {
            let cursor = injections.execute(in: tree)
            cursor.setRange(visible)
            let source = text as NSString
            for region in cursor.resolve(with: context).injections() {
                guard let language = SyntaxHighlighting.language(forInjectionName: region.language),
                      let grammar = language.grammarIndex else { continue }
                if childQueries[grammar] == nil,
                   let data = HighlightQueryCache.bundledData(for: language, kind: .highlights) {
                    childQueries[grammar] = SyntaxLanguage.compileQuery(grammarIndex: grammar, data: data)
                }
                guard let query = childQueries[grammar] else { continue }
                for regionRange in region.ranges.map({ $0.bytes.range }) where NSMaxRange(regionRange) <= source.length {
                    let substring = source.substring(with: regionRange)
                    let child = Parser()
                    guard (try? child.setLanguage(language.parser)) != nil, let parsed = child.parse(substring) else { continue }
                    embedded.append(contentsOf: query.execute(in: parsed).resolve(with: .init(string: substring))
                        .highlights().map { "\(region.language).\($0.name)@\(regionRange.location + $0.range.location):\($0.range.length)" })
                }
            }
        }
        let injectionMS = ms(injectionStart)
        return (highlights.map { "\($0.name)@\($0.range.location):\($0.range.length)" } + embedded,
                matchMS, capturesMS, injectionMS)
    }

    private func ms(_ start: ContinuousClock.Instant) -> Double {
        let c = start.duration(to: clock.now).components
        return Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1e15
    }

    private func cpuMS(_ usage: rusage) -> Double {
        Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000
    }
}

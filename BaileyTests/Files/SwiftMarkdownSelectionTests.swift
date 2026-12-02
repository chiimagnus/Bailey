import XCTest
@testable import Bailey

@MainActor
final class SwiftMarkdownSelectionTests: XCTestCase {
    func testFindQuerySeedRejectsMultilineAndExactUTF16Limit() async throws {
        for length in [524_287, 524_288, 524_289] {
            let document = try await MarkdownDocument.parse(String(repeating: "a", count: length))
            let selection = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
            let seed = MarkdownSelectionText.querySeed(selection, from: document, details: [:], collapsed: [])
            XCTAssertEqual(seed?.utf16.count, length < 524_288 ? length : nil)
        }
        let document = try await MarkdownDocument.parse("first\n\nsecond")
        let selection = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertNil(MarkdownSelectionText.querySeed(selection, from: document, details: [:], collapsed: []))
    }

    func testFindCanonicalUnicodeAndActuallyRenderedFallbackText() async throws {
        let source = "Cafe\u{301} CAFÉ 👩‍🚀 \n\n![unloaded needle](missing.png)\n\n$invalid$\n\n```mermaid\ninvalid diagram\n```"
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let canonical = await MarkdownSelectionText.find("café", in: document)
        let unicode = try XCTUnwrap(canonical)
        XCTAssertEqual(unicode.count, 2)
        XCTAssertEqual(unicode.sourceRanges(at: 0).first, original.range(of: "Cafe\u{301}"))
        XCTAssertEqual(unicode.sourceRanges(at: 1).first, original.range(of: "CAFÉ"))
        let image = try XCTUnwrap(document.blocks.compactMap { block -> NSRange? in
            if case .image(_, _, let source) = block.content { return source }
            return nil
        }.first)
        let unloaded = await MarkdownSelectionText.find("needle", in: document)
        XCTAssertEqual(unloaded?.count, 0)
        let shown = "unloaded needle needle"
        let fallback = await MarkdownSelectionText.find("needle", in: document, fallbacks: [image: shown])
        let matches = try XCTUnwrap(fallback)
        XCTAssertEqual(matches.count, 2)
        let first = try XCTUnwrap(matches.presentation(at: 0))
        let second = try XCTUnwrap(matches.presentation(at: 1))
        XCTAssertEqual(first.range.location, 9)
        XCTAssertEqual(second.range.location, 16)
        let location = try XCTUnwrap(matches.location(at: 0))
        XCTAssertEqual(matches.highlight(blockIndex: location.blockIndex, source: image,
            presentation: .init(source: image, range: .init(location: 0, length: 1), length: shown.utf16.count),
            active: matches.matches.range(at: 0)), nil)
        XCTAssertEqual(matches.highlight(blockIndex: location.blockIndex, source: image,
            presentation: first, active: matches.matches.range(at: 0)), true)
        XCTAssertEqual(matches.highlight(blockIndex: location.blockIndex, source: image,
            presentation: second, active: matches.matches.range(at: 0)), false)
    }

    func testFindUsesOriginalRangesForFallbacksInsideContainers() async throws {
        let diagram = "invalid diagramneedle"
        let fence = "~~~mermaid"
        let raw = String(repeating: "<div>", count: 33) + "rawneedle" + String(repeating: "</div>", count: 33)
        let cases: [(prefix: String, continuation: String, suffix: String)] = [
            ("", "", ""),
            ("> ", "> ", ""),
            ("- ", "  ", ""),
            ("<details open><summary>Summary</summary>\n\n", "", "\n\n</details>")
        ]
        for (prefix, continuation, suffix) in cases {
            let fenced = fence + "\n" + continuation + diagram + "\n" + continuation + "~~~"
            let source = prefix + fenced + suffix + "\n\nAfter"
            let document = try await MarkdownDocument.parse(source)
            let range = (source as NSString).range(of: fenced)
            let hidden = await MarkdownSelectionText.find("diagramneedle", in: document)
            XCTAssertEqual(hidden?.count, 0, source)
            let found = await MarkdownSelectionText.find("diagramneedle", in: document,
                                                        fallbacks: [range: diagram + "\n"])
            XCTAssertEqual(found?.count, 1, source)
            XCTAssertEqual(found?.sourceRanges(at: 0), [range], source)
        }
        for prefix in ["", "> ", "- "] {
            let source = prefix + raw + "\n\nAfter"
            let document = try await MarkdownDocument.parse(source)
            let found = await MarkdownSelectionText.find("rawneedle", in: document)
            XCTAssertEqual(found?.count, 1, prefix)
            XCTAssertEqual(found?.sourceRanges(at: 0), [(source as NSString).range(of: "rawneedle")], prefix)
        }
    }

    func testFindMatchesMappedVisibleTextAcrossFormattingAndSoftBreaks() async throws {
        let source = """
            ---
            title: metadataneedle
            ---

            Read **bold** [link](secretneedle.md)
            &amp; 中文 🧪.

            <!-- hiddenneedle -->
            <script>hiddenneedle</script>

            ![hiddenneedle](image.png)

            $hiddenneedle$

            | firstneedle | secondneedle |
            | --- | --- |
            | thirdneedle | fourthneedle |

            ```swift
            let CODEneedle = 1
            ```
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let combined = await MarkdownSelectionText.find("BOLD link & 中文 🧪", in: document)
        let matches = try XCTUnwrap(combined)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.location(at: 0)?.sourceOffset, original.range(of: "bold").location)
        XCTAssertTrue(matches.sourceRanges(at: 0).contains(original.range(of: "&amp;")))
        XCTAssertTrue(matches.sourceRanges(at: 0).contains { NSIntersectionRange($0, original.range(of: "🧪")).length == 2 })
        for query in ["hiddenneedle", "secretneedle", "firstneedle secondneedle", "firstneedle\tsecondneedle"] {
            let result = await MarkdownSelectionText.find(query, in: document)
            XCTAssertEqual(result?.count, 0, query)
        }
        let metadata = await MarkdownSelectionText.find("metadataneedle", in: document)
        XCTAssertEqual(metadata?.count, 1)
        XCTAssertEqual(metadata?.sourceRanges(at: 0), [original.range(of: "metadataneedle")])
        let code = await MarkdownSelectionText.find("codeneedle", in: document)
        XCTAssertEqual(code?.count, 1)
        XCTAssertEqual(code?.sourceRanges(at: 0), [original.range(of: "CODEneedle")])
    }

    func testFindFollowsReadingOrderAndDisclosureState() async throws {
        let source = """
            [^note]: early needle

            # Visible
            first needle [^note]

            # Collapsible
            hidden needle

            # Last
            <details><summary>summary needle</summary><p>body needle</p></details>
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let heading = try XCTUnwrap(document.headingOutline.first { $0.title == "Collapsible" })
        let detail = try XCTUnwrap(document.detailIdentities.first)
        let result = await MarkdownSelectionText.find(
            "needle", in: document, collapsed: [heading.identity]
        )
        let matches = try XCTUnwrap(result)
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual((0..<matches.count).compactMap { matches.location(at: $0)?.sourceOffset }, [
            original.range(of: "first needle").location + "first ".utf16.count,
            original.range(of: "summary needle").location + "summary ".utf16.count,
            original.range(of: "early needle").location + "early ".utf16.count,
        ])
        let expanded = await MarkdownSelectionText.find("needle", in: document, details: [detail: true])
        XCTAssertEqual(expanded?.count, 5)
    }

    func testFindDenseIndexKeepsEveryOccurrenceAndMapsLastMatch() async throws {
        let source = String(repeating: "needle ", count: 20_000)
        let document = try await MarkdownDocument.parse(source)
        let result = await MarkdownSelectionText.find("needle", in: document)
        let matches = try XCTUnwrap(result)
        XCTAssertEqual(matches.count, 20_000)
        XCTAssertEqual(matches.sourceRanges(at: 19_999), [NSRange(location: 19_999 * 7, length: 6)])
        XCTAssertLessThan(matches.matches.storageBytes, 50_000)
    }

    func testFindScaleAcrossMixedDocumentsAndRepeatedQueries() async throws {
        let template = """
            ## Heading

            needle **needle** [needle](hidden-target)

            > needle

            | needle | needle |
            | --- | --- |

            ```swift
            needle
            ```

            <details><summary>needle</summary><p>hidden needle</p></details>

            """ + "\n"
        for sections in [1, 500, 5_000, 12_500] {
            let source = String(repeating: template, count: sections)
            let document = try await MarkdownDocument.parse(source)
            let started = ContinuousClock.now
            let result = await MarkdownSelectionText.find("needle", in: document)
            let matches = try XCTUnwrap(result)
            let elapsed = started.duration(to: .now)
            XCTAssertEqual(matches.count, sections * 8)
            XCTAssertLessThan(matches.matches.storageBytes, sections * 24 + 1024)
            let original = source as NSString
            for index in [0, matches.count / 2, matches.count - 1] {
                let ranges = matches.sourceRanges(at: index)
                XCTAssertEqual(ranges.map { original.substring(with: $0) }.joined(), "needle")
            }
            var usage = rusage()
            _ = getrusage(RUSAGE_SELF, &usage)
            print("MARKDOWN_FIND_SCALE sections=\(sections) matches=\(matches.count) index_bytes=\(matches.matches.storageBytes) search=\(elapsed) peak_rss_mib=\(Double(usage.ru_maxrss) / 1_048_576)")
            if sections == 500 {
                var samples: [Duration] = []
                for index in 0..<30 {
                    let start = ContinuousClock.now
                    let found = await MarkdownSelectionText.find(index.isMultiple(of: 2) ? "NEEDLE" : "hidden-target", in: document)
                    XCTAssertEqual(found?.count, index.isMultiple(of: 2) ? sections * 8 : 0)
                    samples.append(start.duration(to: .now))
                }
                samples.sort()
                print("MARKDOWN_FIND_HOT n=30 p50=\(samples[15]) p95=\(samples[28]) worst=\(samples[29])")
            }
            if sections == 12_500 {
                let cancelled = Task { await MarkdownSelectionText.find("needle", in: document) }
                cancelled.cancel()
                let value = await cancelled.value
                XCTAssertNil(value)
            }
        }
    }

    func testFindAtRealMixedMarkdownFileCapacity() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_MARKDOWN_CAPACITY"] == "1" else {
            throw XCTSkip("Set BAILEY_MARKDOWN_CAPACITY=1 for the real 32 MiB Markdown boundary")
        }
        let prose = String(repeating: "Measured deformation, loading history, specimen geometry, and residual strength. 中文 e\u{301} 🧪. ", count: 160)
        let section = """
            ## Capacity section

            needle **needle** [needle](hidden-target)

            > needle

            | needle | needle |
            | --- | --- |

            ```swift
            needle
            ```

            <details><summary>needle</summary><p>hidden needle</p></details>

            ![hidden-target](absent.png)

            $hidden-target$

            \(prose)

            """ + "\n"
        let bytes = Data(section.utf8)
        let tail = Data("\n\nFinal capacity needle.\n".utf8)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        defer { try? FileManager.default.removeItem(at: path) }
        for size in [1 << 20, 8 << 20, FileTab.maxTextBytes] {
            let sections = (size - tail.count) / bytes.count
            var original = Data(capacity: size)
            for _ in 0..<sections { original.append(bytes) }
            original.append(Data(repeating: 32, count: size - original.count - tail.count))
            original.append(tail)
            XCTAssertEqual(original.count, size)
            try original.write(to: path, options: .atomic)
            let started = ContinuousClock.now
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            let consumer = UUID()
            await file.retainMarkdown(consumer)?.value
            let parseElapsed = started.duration(to: .now)
            weak var retiredSnapshot = file.currentMarkdownSnapshot
            do {
                let snapshot = try XCTUnwrap(file.currentMarkdownSnapshot)
                let searchStart = ContinuousClock.now
                let found = await MarkdownSelectionText.find("needle", in: snapshot.document)
                let matches = try XCTUnwrap(found)
                let searchElapsed = searchStart.duration(to: .now)
                XCTAssertEqual(matches.count, sections * 8 + 1)
                let raw = file.text as NSString
                for index in [0, matches.count / 2, matches.count - 1] {
                    XCTAssertEqual(matches.sourceRanges(at: index).map { raw.substring(with: $0) }.joined(), "needle")
                }
                let hidden = await MarkdownSelectionText.find("hidden-target", in: snapshot.document)
                XCTAssertEqual(hidden?.count, 0)
                var usage = rusage()
                _ = getrusage(RUSAGE_SELF, &usage)
                print("MARKDOWN_FILE_CAPACITY bytes=\(size) blocks=\(snapshot.document.blocks.count) matches=\(matches.count) read_parse=\(parseElapsed) search=\(searchElapsed) peak_rss_mib=\(Double(usage.ru_maxrss) / 1_048_576)")
            }
            file.releaseMarkdown(consumer)
            XCTAssertNil(file.currentMarkdownSnapshot)
            XCTAssertNil(retiredSnapshot, "Closing the final reader must release the parsed snapshot")
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: path), original)
        }
    }

    func testPartialSelectionInHTMLUsesOriginalTextNodeAndEntityRanges() async throws {
        let source = [
            "---", "name: 中文 🧪", "---", "",
            "> <div>", "> <p>重复 e\u{301} &amp; 尾</p>",
            "> <p><strong>重复 e\u{301} &amp; 尾</strong></p>", "> </div>", "",
            "After block"
        ].joined(separator: "\r\n")
        let original = source as NSString
        let selected = original.range(of: "e\u{301} &amp;", options: .backwards)
        let entity = original.range(of: "&amp;", options: .backwards)
        let document = try await MarkdownDocument.parse(source)

        XCTAssertEqual(MarkdownSelectionText.copy(selected, from: document), "e\u{301} &")
        XCTAssertEqual(MarkdownSelectionText.copy(entity, from: document), "&")
    }

    func testHTMLSelectionRetainsEntityBoundariesAcrossLinesAndTableCells() async throws {
        let source = """
            1. <table>
               <tr><th>Label</th><th>Value</th></tr>
               <tr><td>前 &copy
               中文</td><td>🧪 &#x1F680; &amp; 尾</td></tr>
               </table>
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        for (raw, shown) in [("&copy", "©"), ("中文", "中文"), ("&#x1F680;", "🚀"), ("&amp;", "&")] {
            let range = original.range(of: raw)
            XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), shown, raw)
        }
    }

    func testHTMLCommentsAndExecutableContentAreNotReadableBlocks() async throws {
        let source = """
            Before <!-- inline secret --> after.

            <!-- block secret -->

            <script>script secret</script>

            <style>style secret</style>

            <div><p>Visible</p><!-- nested secret --><script>nested script</script></div>

            End.
            """
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document),
                       "Before  after.\n\nVisible\n\nEnd.")
        XCTAssertEqual(document.blocks.count, 3, "Hidden HTML must not leave empty reader rows")
    }

    func testDeepHTMLDoesNotSilentlyLoseVisibleContent() async throws {
        let source = String(repeating: "<div>", count: 40) + "Deep visible text"
            + String(repeating: "</div>", count: 40) + "\n\nAfter."
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        let copied = MarkdownSelectionText.copy(range, from: document)
        XCTAssertTrue(copied.contains("Deep visible text"), copied)
        XCTAssertTrue(copied.contains("After."), copied)
    }

    func testHTMLProjectionBudgetRetainsReadableFallbackAndFollowingBlocks() async throws {
        let opening = "<p title='", closing = "'>visible</p>"
        for delta in [-1, 0, 1] {
            let length = MarkdownHTML.byteLimit + delta
            let raw = opening + String(repeating: "a", count: length - opening.utf8.count - closing.utf8.count) + closing
            XCTAssertEqual(raw.utf8.count, length)
            XCTAssertEqual(MarkdownHTML.parse(raw) != nil, delta <= 0)
            let document = try await MarkdownDocument.parse(raw + "\n\nAfter budget 🧪.")
            let all = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
            let copied = MarkdownSelectionText.copy(all, from: document)
            XCTAssertTrue(copied.contains("visible"))
            XCTAssertTrue(copied.hasSuffix("After budget 🧪."))
            if delta > 0 {
                guard case .rawHTML(let fallback, _) = document.blocks.first?.content else {
                    return XCTFail("Over-budget HTML must be displayed as readable source")
                }
                XCTAssertEqual(fallback, raw)
            }
        }
        for depth in [31, 32, 33, 64] {
            let source = String(repeating: "<div>", count: depth) + "deep" + String(repeating: "</div>", count: depth)
            XCTAssertEqual(MarkdownHTML.parse(source) != nil, depth <= 32)
            let document = try await MarkdownDocument.parse(source + "\n\nAfter depth.")
            let all = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
            let copy = MarkdownSelectionText.copy(all, from: document)
            XCTAssertTrue(copy.contains("deep") && copy.hasSuffix("After depth."))
        }
        let siblings = String(repeating: "<mark>same</mark> ", count: 2_048)
        let document = try await MarkdownDocument.parse("<p>" + siblings + "tail</p>")
        let all = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(all, from: document), String(repeating: "same ", count: 2_048) + "tail")
    }

    func testStaticHTMLFormattingAcrossContainersAndPhysicalLineEndings() async throws {
        let tags = ["b", "strong", "i", "em", "cite", "dfn", "var", "s", "del", "strike",
                    "code", "kbd", "tt", "samp", "ins", "u", "sup", "sub", "small", "mark",
                    "span", "abbr", "time", "ruby", "q"]
        let raw = "重复 e\u{301} العربية 日本語 🧪 &NotEqualTilde; &#x1F680; &amp;"
        let rendered = "重复 e\u{301} العربية 日本語 🧪 ≂̸ 🚀 &"
        for ending in ["\n", "\r\n", "\r"] {
            for tag in tags {
                let markup = "<" + tag.uppercased() + " title='one' title=two>" + raw + "</" + tag + ">"
                let bodies = [
                    "Before " + markup + " after",
                    "# Before " + markup + " after",
                    "<p>Before " + markup + " after</p>",
                    "> <p>Before " + markup + " after</p>",
                    "- List" + ending + ending + "\t<p>Before " + markup + " after</p>",
                    "| Head |" + ending + "| --- |" + ending + "| " + markup + " |",
                    "[Before " + markup + " after](Guide.md)"
                ]
                for body in bodies {
                    let source = ["\u{FEFF}---", "title: 映射 🧪", "---", "", body, "", "After all."].joined(separator: ending)
                    let document = try await MarkdownDocument.parse(source)
                    let original = source as NSString
                    let all = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
                    let copied = MarkdownSelectionText.copy(all, from: document)
                    XCTAssertTrue(copied.contains(rendered), "\(tag) \(body.debugDescription): \(copied)")
                    XCTAssertTrue(copied.contains("After all."), body)
                    for (token, expected) in [("重复", "重复"), ("e\u{301}", "e\u{301}"),
                        ("العربية", "العربية"), ("日本語", "日本語"), ("🧪", "🧪"),
                        ("&NotEqualTilde;", "≂̸"), ("&#x1F680;", "🚀"), ("&amp;", "&")] {
                        // The repeated 🧪 in metadata is deliberately excluded.
                        let range = original.range(of: token, options: .backwards)
                        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), expected,
                                       "\(tag) \(body.debugDescription) \(token)")
                    }
                }
            }
        }
    }

    func testCodeAndPreformattedHTMLRetainPartialTabSourceRanges() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            for lines in [
                ["- List", "", "  ```", "\t重复 🧪", "\t后续", "  ```"],
                ["- List", "", "  <pre>", "\t重复 🧪", "\t后续", "  </pre>"]
            ] {
                let source = lines.joined(separator: ending)
                let original = source as NSString
                let document = try await MarkdownDocument.parse(source)
                for token in ["重复", "🧪", "后续"] {
                    XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: token), from: document), token, source)
                }
            }
        }
    }

    func testHTMLCopySeparatesVisibleParagraphsWithoutCopyingMarkup() async throws {
        let source = "<div><p>First paragraph</p><p>Second paragraph<br>next line</p></div>"
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document),
                       "First paragraph\n\nSecond paragraph\nnext line")
    }

    func testHTMLCollapsesOrdinaryWhitespaceAcrossFormatsButPreservesPreformattedText() async throws {
        let source = "<p>  First \t \r\n <strong>  second  </strong>  third<br>  fourth &nbsp; fifth </p>\n\n<pre>  a\t b\n    c &amp; d  </pre>"
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document),
                       "First second third\nfourth \u{00a0} fifth\n\n  a\t b\n    c & d  ")
        let original = source as NSString
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: " \t \r\n "), from: document), " ")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "&nbsp;"), from: document), "\u{00a0}")
    }

    func testHTMLInlineImageCopyPreservesWhitespaceAndExactTokens() async throws {
        let image = "<img src=\"badge.png\" alt=\"Badge\">"
        let cases = [
            ("Before " + image + " after", "Before Badge after"),
            ("<p>Before  " + image + "  after</p>", "Before Badge after"),
            ("<p>Before<a href=\"guide.md\">" + image + "</a>after</p>", "BeforeBadgeafter"),
            ("<p>Before " + image + "<br>after</p>", "Before Badge\nafter"),
            ("> Before " + image + " after", "Before Badge after")
        ]
        for (source, expected) in cases {
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            XCTAssertEqual(MarkdownSelectionText.copy(NSRange(location: 0, length: original.length), from: document),
                           expected, source)
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: image), from: document), "Badge", source)
        }
    }

    func testHTMLImageAltCopyUsesOriginalTokenRanges() async throws {
        let source = "\u{FEFF}---\r\nname: 中文 🧪\r\n---\r\n\r\n前文 <img src=\"one.png\" alt=\"First\"> 中间 <img src=\"two.svg\" alt=\"Second\"> 后文。\r\n\r\n> <div>文字 <img src=\"three.png\" alt=\"Third\"> 尾</div>"
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        for (token, alt) in [("<img src=\"one.png\" alt=\"First\">", "First"),
                             ("<img src=\"two.svg\" alt=\"Second\">", "Second"),
                             ("<img src=\"three.png\" alt=\"Third\">", "Third")] {
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: token), from: document), alt, token)
        }
    }

    func testImageAltCopyUsesOriginalImageTokenRanges() async throws {
        let source = "# Images\n\n中文 🧪 before ![First](first.png) then ![Second](second.svg) end.\n"
        let document = try await MarkdownDocument.parse(source)
        let paragraph = try XCTUnwrap(document.blocks.first { block in
            if case .paragraph(let inline) = block.content {
                return inline.contains { if case .image = $0 { return true }; return false }
            }
            return false
        })
        guard case .paragraph(let inline) = paragraph.content else {
            return XCTFail("Missing inline image paragraph")
        }
        let ranges = inline.compactMap { item -> NSRange? in
            guard case .image(_, _, let source) = item else { return nil }
            return source
        }
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(MarkdownSelectionText.copy(ranges[0], from: document), "First")
        XCTAssertEqual(MarkdownSelectionText.copy(ranges[1], from: document), "Second")
        let combined = NSRange(location: ranges[0].location,
                               length: NSMaxRange(ranges[1]) - ranges[0].location)
        XCTAssertEqual(MarkdownSelectionText.copy(combined, from: document), "First then Second")
    }

    func testFormulaSemanticCopyRespectsExactSourceIntervalWithoutAdjacentText() async throws {
        let source = "# Equations\n\n中文 🧪 before $x_i+y$ between $z^2$ after.\n"
        let document = try await MarkdownDocument.parse(source)
        let paragraph = try XCTUnwrap(document.blocks.first { block in
            if case .paragraph(let inline) = block.content {
                return inline.contains { if case .math = $0 { return true }; return false }
            }
            return false
        })
        guard case .paragraph(let inline) = paragraph.content else {
            return XCTFail("Missing formula paragraph")
        }
        let ranges = inline.compactMap { item -> NSRange? in
            guard case .math(_, _, let source) = item else { return nil }
            return source
        }
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual((source as NSString).substring(with: ranges[0]), "$x_i+y$")
        XCTAssertEqual((source as NSString).substring(with: ranges[1]), "$z^2$")
        XCTAssertEqual(MarkdownSelectionText.copy(ranges[0], from: document), "x_i+y")
        XCTAssertEqual(MarkdownSelectionText.copy(ranges[1], from: document), "z^2")
        let spanning = NSRange(location: ranges[0].location,
                               length: NSMaxRange(ranges[1]) - ranges[0].location)
        XCTAssertEqual(MarkdownSelectionText.copy(spanning, from: document),
                       "x_i+y between z^2",
                       "Only the visible formula labels and intervening text should be copied")
    }

    func testReadingSelectionAcrossReorderedFootnotesAndBodyUsesOnlyVisibleInterval() async throws {
        let source = """
            # Heading

            Reference[^second] and first[^first].

            [^first]: FIRST_NOTE_TEXT.

            BODY_MUST_NOT_BE_SELECTED

            [^second]: SECOND_NOTE_TEXT.

            ## Tail

            TAIL_ALPHA TAIL_OMEGA.
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        func position(_ text: String, end: Bool = false) throws -> MarkdownReadingPosition {
            let range = original.range(of: text)
            let index = try XCTUnwrap(document.sourceIndex.block(containing: range))
            return .init(blockIndex: index, sourceOffset: end ? NSMaxRange(range) : range.location)
        }
        let tail = try position("TAIL_OMEGA.")
        let first = try position("FIRST_NOTE_TEXT", end: true)
        let second = try position("SECOND_NOTE_TEXT", end: true)
        XCTAssertLessThan(tail, second)
        XCTAssertLessThan(second, first)
        for selection in [
            MarkdownReadingSelection(between: tail, and: first),
            MarkdownReadingSelection(between: first, and: tail)
        ] {
            let text = MarkdownSelectionText.copy(selection, from: document)
            XCTAssertTrue(text.hasPrefix("TAIL_OMEGA."), text)
            XCTAssertTrue(text.contains("SECOND_NOTE_TEXT."), text)
            XCTAssertTrue(text.hasSuffix("FIRST_NOTE_TEXT"), text)
            XCTAssertFalse(text.contains("BODY_MUST_NOT_BE_SELECTED"), text)
            XCTAssertLessThan(try XCTUnwrap(text.range(of: "SECOND_NOTE_TEXT")).lowerBound,
                              try XCTUnwrap(text.range(of: "FIRST_NOTE_TEXT")).lowerBound)
        }
        let onlyNotes = MarkdownReadingSelection(
            between: try position("SECOND_NOTE_TEXT"), and: first
        )
        let notes = MarkdownSelectionText.copy(onlyNotes, from: document)
        XCTAssertTrue(notes.hasPrefix("SECOND_NOTE_TEXT"), notes)
        XCTAssertTrue(notes.hasSuffix("FIRST_NOTE_TEXT"), notes)
        XCTAssertFalse(notes.contains("TAIL_OMEGA"), notes)
        let all = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(all, from: document),
                       MarkdownSelectionText.copy(NSRange(location: 0, length: original.length), from: document))
        let gap = original.range(of: "\n\nBODY_MUST_NOT_BE_SELECTED")
        XCTAssertNil(document.sourceIndex.block(containing: gap),
                     "Exact glyph lookup must not use the nearest-source fallback")
    }

    func testFootnoteDefinitionBeforeTrailingBodyKeepsEverySourceRange() async throws {
        let source = """
            # Footnote selection

            FIRST_BLOCK with a reference[^note].

            [^note]: Definition text.

            FINAL_TAIL_VISIBLE after the footnote definition.
            """
        let document = try await MarkdownDocument.parse(source)
        let spans = document.blocks.map { "\($0.line): \(String(describing: $0.sourceRange))" }
            .joined(separator: "; ")
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        let tail = (source as NSString).range(of: "FINAL_TAIL_VISIBLE")
        let tailIndex = try XCTUnwrap(document.sourceIndex.block(containing: tail))
        let tailSource = try XCTUnwrap(document.blocks[tailIndex].sourceRange)
        XCTAssertEqual(range.range(in: tailIndex, source: tailSource), tailSource,
                       "Select All must include trailing body even when the last rendered note precedes it in source")
        let copied = MarkdownSelectionText.copy(range, from: document)
        XCTAssertTrue(copied.contains("FIRST_BLOCK")
                      && copied.contains("Definition text.")
                      && copied.contains("FINAL_TAIL_VISIBLE"),
                      "All rendered blocks must have original source ranges: \(spans) / \(copied)")
    }

    func testCollapsedHeadingExcludesHiddenBodyFromReaderSelectAllAndCopy() async throws {
        let source = """
            # Outline

            BEGIN_VISIBLE

            ## Folded

            SECRET_TEXT_NOT_VISIBLE

            ### Child

            CHILD_TEXT_NOT_VISIBLE

            ## Kept

            END_VISIBLE
            """
        let document = try await MarkdownDocument.parse(source)
        let heading = try XCTUnwrap(document.headingOutline.first { $0.anchor == "folded" })
        let collapsed: Set<MarkdownDocument.HeadingIdentity> = [heading.identity]
        let visibleRange = try XCTUnwrap(MarkdownSelectionText.fullSelection(
            in: document, collapsed: collapsed
        ))
        let copied = MarkdownSelectionText.copy(visibleRange, from: document, collapsed: collapsed)
        XCTAssertTrue(copied.contains("BEGIN_VISIBLE") && copied.contains("END_VISIBLE"), copied)
        XCTAssertTrue(copied.contains("Folded"), copied)
        XCTAssertFalse(copied.contains("SECRET_TEXT_NOT_VISIBLE"), copied)
        XCTAssertFalse(copied.contains("CHILD_TEXT_NOT_VISIBLE"), copied)
        let original = MarkdownSelectionText.copy(visibleRange, from: document)
        XCTAssertTrue(original.contains("SECRET_TEXT_NOT_VISIBLE"))
    }

    func testDisclosureStateFollowsUnrelatedSourceInsertion() async throws {
        let source = "<details><summary>Notes</summary><p>Retained body</p></details>"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let state = file.markdownDetailsState
        let key = MarkdownHTML.DetailIdentity.source((source as NSString).range(of: "<details>"))
        let initial = try await MarkdownDocument.parse(source)
        XCTAssertEqual(initial.detailIdentities, [key])
        state.toggle(key, initiallyOpen: false)
        let prefix = "# Added heading 🧪\n\n"
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: prefix)
        let edited = prefix + source
        let document = try await MarkdownDocument.parse(edited)
        state.reconcile(with: document)
        let moved = MarkdownHTML.DetailIdentity.source((edited as NSString).range(of: "<details>"))
        XCTAssertEqual(state.expanded, [moved: true])
        let copied = MarkdownSelectionText.copy(NSRange(location: 0, length: edited.utf16.count),
                                                 from: document, details: state.expanded)
        XCTAssertTrue(copied.contains("Retained body"), "A source insertion must not lose the manually expanded disclosure")

        let body = (edited as NSString).range(of: "Retained body")
        file.nativeTextStorage.replaceCharacters(in: body, with: "Updated body")
        let updated = try await MarkdownDocument.parse(file.nativeTextStorage.string)
        state.reconcile(with: updated)
        XCTAssertEqual(state.expanded, [moved: true])

        file.nativeTextStorage.replaceCharacters(in: (edited as NSString).range(of: "<details>"),
                                                 with: "<details open>")
        let changed = try await MarkdownDocument.parse(file.nativeTextStorage.string)
        state.reconcile(with: changed)
        XCTAssertTrue(state.expanded.isEmpty, "Editing the opening token must discard the previous override")
        XCTAssertTrue(MarkdownSelectionText.copy(try XCTUnwrap(MarkdownSelectionText.fullSelection(in: changed)),
                                                from: changed, details: state.expanded).contains("Updated body"))
    }

    func testDisclosureOpeningTokenIdentityAndContextRemoval() async throws {
        let opening = "<details title=\"🧪 > example\" open>"
        let source = "> " + opening + "<summary>Same</summary><p>First</p></details>\r\n\r\n"
            + opening + "<summary>Same</summary><p>Second</p></details>"
        let original = source as NSString
        let first = MarkdownHTML.DetailIdentity.source(original.range(of: opening))
        let second = MarkdownHTML.DetailIdentity.source(original.range(of: opening, options: .backwards))
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.detailIdentities, [first, second])

        let state = MarkdownDetailsState()
        state.toggle(first, initiallyOpen: true)
        XCTAssertEqual(state.expanded, [first: false])
        let copied = MarkdownSelectionText.copy(NSRange(location: 0, length: original.length),
                                                from: document, details: state.expanded)
        XCTAssertFalse(copied.contains("First"))
        XCTAssertTrue(copied.contains("Second"))

        // A change outside the opening token can turn a disclosure into literal code.
        let prefix = "```html\r\n"
        state.move(by: NSRange(location: 0, length: prefix.utf16.count), delta: prefix.utf16.count)
        let code = try await MarkdownDocument.parse(prefix + source + "\r\n```")
        state.reconcile(with: code)
        XCTAssertTrue(code.detailIdentities.isEmpty)
        XCTAssertTrue(state.expanded.isEmpty)
    }

    func testDetailsToggleChangesCopyAndKeepsOriginalDocument() async throws {
        let source = "<details><summary>Read more</summary><p>Secret body</p></details>"
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(document.blocks.first?.sourceRange)
        let key = MarkdownHTML.DetailIdentity.source((source as NSString).range(of: "<details>"))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), "Read more")
        XCTAssertTrue(MarkdownSelectionText.copy(range, from: document,
                                                details: [key: true]).contains("Secret body"))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document,
                                                 details: [key: false]), "Read more")
    }

    func testDetailsContinuationInsideQuotesAndLists() async throws {
        for (prefix, source) in [
            ("quoted", """
            > <details><summary>Quoted summary</summary>
            >
            > **quoted hidden body**
            >
            > </details>

            Outside
            """),
            ("listed", """
            - <details><summary>Listed summary</summary>

              **listed hidden body**

              </details>

            Outside
            """)
        ] {
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            let range = NSRange(location: 0, length: original.length)
            let copied = MarkdownSelectionText.copy(range, from: document)
            XCTAssertTrue(copied.contains("summary"), copied)
            XCTAssertTrue(copied.contains("Outside"), copied)
            XCTAssertFalse(copied.contains("hidden body"), copied)
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: prefix + " hidden body"), from: document), "")
            let openSource = source.replacingOccurrences(of: "<details>", with: "<details open>")
            let openDocument = try await MarkdownDocument.parse(openSource)
            let body = (openSource as NSString).range(of: prefix + " hidden body")
            XCTAssertEqual(MarkdownSelectionText.copy(body, from: openDocument), prefix + " hidden body")
        }
    }

    func testAdjacentDetailsSharingHTMLBlockKeepIndependentVisibility() async throws {
        let source = """
            <details><summary>First</summary>

            First hidden

            </details>
            <details><summary>Second</summary>

            Second hidden

            </details>

            After
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let full = NSRange(location: 0, length: original.length)
        XCTAssertEqual(document.blocks.count, 2)
        XCTAssertEqual(MarkdownSelectionText.copy(full, from: document), "First\n\nSecond\n\nAfter")
        for index in 0...1 {
            let open = [MarkdownHTML.DetailIdentity.source(original.range(of: "<details>", options: index == 0 ? [] : .backwards)): true]
            let copied = MarkdownSelectionText.copy(full, from: document, details: open)
            XCTAssertEqual(copied.contains("First hidden"), index == 0, copied)
            XCTAssertEqual(copied.contains("Second hidden"), index == 1, copied)
        }
    }

    func testUnclosedDetailsDoNotConsumeFollowingMarkdown() async throws {
        let source = """
            <details><summary>Summary</summary>

            **Preserved body**

            <!-- </details> -->

            Following paragraph
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let copied = MarkdownSelectionText.copy(NSRange(location: 0, length: original.length), from: document)
        XCTAssertTrue(copied.contains("Preserved body"), copied)
        XCTAssertTrue(copied.contains("Following paragraph"), copied)
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Preserved body"), from: document), "Preserved body")
    }

    func testRepeatedDetailsHaveIndependentCopyVisibility() async throws {
        let source = """
            <details><summary>First</summary><p>FIRST_SECRET</p></details>
            <details><summary>Second</summary><p>SECOND_SECRET</p></details>
            """
        let document = try await MarkdownDocument.parse(source)
        let copiedRange = NSRange(location: 0, length: source.utf16.count)
        let baseline = MarkdownSelectionText.copy(copiedRange, from: document)
        XCTAssertFalse(baseline.contains("FIRST_SECRET") || baseline.contains("SECOND_SECRET"))
        let expanded = MarkdownSelectionText.copy(copiedRange, from: document,
                                                 details: [MarkdownHTML.DetailIdentity.source((source as NSString).range(of: "<details>")): true])
        XCTAssertTrue(expanded.contains("FIRST_SECRET"), expanded)
        XCTAssertFalse(expanded.contains("SECOND_SECRET"), expanded)
    }

    func testDefinitionListsAndCaptionedFiguresKeepTheirVisibleTextAndSourceRanges() async throws {
        let source = """
            <dl>
            <dt>Term <strong>重复</strong></dt>
            <dd>Definition &amp; explanation</dd>
            <dt>Second term</dt>
            <dd><a href="guide.md">Guide</a></dd>
            </dl>

            <table>

            <tr>

            <td><figure>

            <img src="plot.png" alt="Plot"><br>

            <figcaption>Figure <strong>caption</strong></figcaption></figure></td>

            </tr>

            </table>

            After
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let full = NSRange(location: 0, length: original.length)
        XCTAssertEqual(document.blocks.count, 3)
        let copied = MarkdownSelectionText.copy(full, from: document)
        for text in ["Term 重复", "Definition & explanation", "Second term", "Guide", "Plot", "Figure caption", "After"] {
            XCTAssertTrue(copied.contains(text), copied)
        }
        XCTAssertFalse(copied.contains("<"), copied)
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "&amp;"), from: document), "&")
        let caption = original.range(of: "caption", options: .backwards, range: original.range(of: "Figure <strong>caption"))
        XCTAssertEqual(MarkdownSelectionText.copy(caption, from: document), "caption")
    }

    func testHTMLContainersRetainMarkdownASTAcrossBlankLines() async throws {
        let tags = [("div", ""), ("blockquote", ""), ("figure", "figcaption"),
                    ("dl", "dd"), ("ul", "li"), ("ol", "li")]
        for (outer, inner) in tags {
            let opening = "<\(outer)>" + (inner.isEmpty ? "" : "<\(inner)>")
            let closing = (inner.isEmpty ? "" : "</\(inner)>") + "</\(outer)>"
            let source = opening + "\n\n**中文 body** [Guide](guide.md)\n\n" + closing + "\n\nAfter"
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            XCTAssertEqual(document.blocks.count, 2, source)
            let copied = MarkdownSelectionText.copy(NSRange(location: 0, length: original.length), from: document)
            XCTAssertTrue(copied.contains("中文 body Guide"), copied)
            XCTAssertTrue(copied.hasSuffix("After"), copied)
            XCTAssertFalse(copied.contains("<"), copied)
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "中文 body"), from: document), "中文 body")
        }
    }

    func testHTMLTableCaptionAndMergedCellsCopyActualContentOnce() async throws {
        let source = """
            <table>
            <caption>试验 &amp; result</caption>
            <thead><tr><th colspan="2">Group</th><th>Score</th></tr></thead>
            <tbody><tr><th rowspan="2">Material</th><td>First</td><td align="right">10</td></tr>
            <tr><td>Second</td><td>20</td></tr></tbody>
            <tfoot><tr><td colspan="3">Total</td></tr></tfoot>
            </table>
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let full = NSRange(location: 0, length: original.length)
        XCTAssertEqual(MarkdownSelectionText.copy(full, from: document),
                       "试验 & result\n\nGroup\tScore\nMaterial\tFirst\t10\nSecond\t20\nTotal")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "试验"), from: document), "试验")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "&amp;"), from: document), "&")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Material"), from: document), "Material")
    }

    func testDetailsSummaryUsesVisibleFormattingAndExactSourceRanges() async throws {
        let source = "<details><summary>Read <strong>重复 &amp; more</strong> <code>next</code></summary>Hidden body</details>"
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        XCTAssertEqual(MarkdownSelectionText.copy(NSRange(location: 0, length: original.length), from: document),
                       "Read 重复 & more next")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "重复"), from: document), "重复")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "&amp;"), from: document), "&")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "next"), from: document), "next")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Hidden body"), from: document), "")
    }

    func testDetailsKeepMarkdownBlocksAcrossBlankLinesAndRealClosingTags() async throws {
        let source = """
            Before

            <details>
            <summary>Outer <strong>summary</strong></summary>

            **Bold body** and [link](README.md)

            ```html
            </details>
            ```

            <details open><summary>Inner summary</summary>

            - Nested list

            </details>

            Tail inside

            </details>

            After
            """.replacingOccurrences(of: "\n", with: "\r\n")
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let full = NSRange(location: 0, length: original.length)
        XCTAssertEqual(document.blocks.count, 3)
        XCTAssertEqual(MarkdownSelectionText.copy(full, from: document), "Before\n\nOuter summary\n\nAfter")
        let open = [MarkdownHTML.DetailIdentity.source(original.range(of: "<details>")): true]
        let expanded = MarkdownSelectionText.copy(full, from: document, details: open)
        XCTAssertTrue(expanded.contains("Bold body and link"), expanded)
        XCTAssertTrue(expanded.contains("</details>"), "Literal code must not close the container")
        XCTAssertTrue(expanded.contains("- Nested list"), expanded)
        XCTAssertTrue(expanded.contains("Tail inside"), expanded)
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Bold body"), from: document, details: open), "Bold body")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Bold body"), from: document), "")
    }

    func testClosedHTMLDetailsCopiesOnlyVisibleSummary() async throws {
        let source = "<details><summary>Read more</summary><p>SECRET content</p></details>"
        let document = try await MarkdownDocument.parse(source)
        let first = try XCTUnwrap(document.blocks.first?.sourceRange)
        XCTAssertEqual(MarkdownSelectionText.copy(first, from: document), "Read more",
                       "Collapsed details must not copy their invisible body")
    }

    func testExpandedHTMLDetailsCopiesSummaryAndVisibleBody() async throws {
        let source = "<details open><summary>Read more</summary><p>Visible content</p></details>"
        let document = try await MarkdownDocument.parse(source)
        let first = try XCTUnwrap(document.blocks.first?.sourceRange)
        XCTAssertTrue(MarkdownSelectionText.copy(first, from: document).contains("Read more"))
        XCTAssertTrue(MarkdownSelectionText.copy(first, from: document).contains("Visible content"))
    }

    func testTwoThousandTaskListItemsCopyWithoutTruncation() async throws {
        let source = (0..<2_000).map { index in
            "- [\(index.isMultiple(of: 2) ? "x" : " ")] Task \(index) 中文 🛰️"
        }.joined(separator: "\n")
        let document = try await MarkdownDocument.parse(source)
        let copied = MarkdownSelectionText.copy(
            NSRange(location: 0, length: source.utf16.count), from: document
        )
        XCTAssertEqual(copied, source)
    }

    func testCheckedAndNestedListsRetainTheirVisibleHierarchy() async throws {
        let source = "- [x] Complete\n- [ ] Pending\n  - Child line\n"
        let document = try await MarkdownDocument.parse(source)
        let first = try XCTUnwrap(document.blocks.first?.sourceRange)
        XCTAssertEqual(MarkdownSelectionText.copy(first, from: document),
                       "- [x] Complete\n- [ ] Pending\n  - Child line")
    }

    func testQuotedTasksKeepTheirStateAndOnlyTheLabelHasTextCoordinates() async throws {
        let source = [
            "> - [X] 完成 🧪", ">   - [ ] Nested", "> - [ ] Pending",
            "> - \\[x] Literal", "> - &#91;x] Entity", "> - [x]unseparated",
        ].joined(separator: "\r\n")
        let document = try await MarkdownDocument.parse(source)
        guard case .quote(let blocks) = document.blocks.first?.content,
              case .list(_, _, let items) = blocks.first,
              items.count == 5,
              case .paragraph(let label) = items[0].blocks.first,
              case .text("完成 🧪", let labelRange) = label.first,
              case .list(_, _, let nested) = items[0].blocks.last else {
            return XCTFail("A quoted task must have a state, a marker-free label and its nested list")
        }
        XCTAssertEqual(items.map(\.checked), [true, false, nil, nil, nil])
        XCTAssertEqual(nested.map(\.checked), [false])
        let expected = (source as NSString).range(of: "完成 🧪")
        XCTAssertEqual(labelRange, expected)
        XCTAssertEqual(MarkdownSelectionText.copy(expected, from: document), "完成 🧪")
        let full = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(full, from: document),
                       "- [x] 完成 🧪\n  - [ ] Nested\n- [ ] Pending\n- [x] Literal\n- [x] Entity\n- [x]unseparated")
    }

    func testGitHubStaticQuotesRubyAndHighlightsKeepTheirVisibleContent() async throws {
        let markup = #"<mark>高亮 &amp; **bold**</mark> <q>outer <q>inner</q></q> <ruby>漢<rp>(</rp><rt>かん</rt><rp>)</rp></ruby> word<wbr>break"#
        let inline = "Before " + markup + " after."
        let block = "<p>" + markup.replacingOccurrences(of: "**bold**", with: "<b>bold</b>") + "</p>"
        let expected = "高亮 & bold “outer ‘inner’” 漢かん wordbreak"
        for (source, visible) in [(inline, "Before " + expected + " after."), (block, expected)] {
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
            XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), visible)
            for text in ["高亮", "inner", "かん"] {
                XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: text), from: document), text)
            }
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "&amp;"), from: document), "&")
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "<rp>(</rp>"), from: document), "")
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "<wbr>"), from: document), "")
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "<q>"), from: document), "“")
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "</q>"), from: document), "’")
        }
    }

    func testInlineAndBlockHTMLShareVisibleFormattingAndSourceCoordinates() async throws {
        let source = """
            # Stress <sup>2</sup>

            Before <ins>**Bold** &amp; `code`</ins> and <sub>重复 🧪</sub>.

            <p>Block <ins>underlined</ins> and <sup>重复 🧪</sup>.</p>
            """
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.headingOutline.first?.title, "Stress 2")
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document),
                       "Stress 2\n\nBefore Bold & code and 重复 🧪.\n\nBlock underlined and 重复 🧪.")
        let original = source as NSString
        for selected in [original.range(of: "重复 🧪"), original.range(of: "重复 🧪", options: .backwards)] {
            XCTAssertEqual(MarkdownSelectionText.copy(selected, from: document), "重复 🧪")
        }
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "&amp;"), from: document), "&")
    }

    func testInlineHTMLRetainsMarkdownChildrenAndHidesExecutableNodes() async throws {
        let source = """
            Before <a href="Guide.md"><strong>**Nested** `code`</strong></a> after.
            Inline <script>not visible</script> and <style>not visible either</style> text.
            """
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document),
                       "Before Nested code after. Inline  and  text.")
    }

    func testLongInlineHTMLAttributeDoesNotDisableValidFormatting() async throws {
        let source = "Before <span title=\"" + String(repeating: "a", count: 9_000)
            + "\">Visible</span> after."
        let document = try await MarkdownDocument.parse(source)
        let range = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
        XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), "Before Visible after.")
    }

    func testInlineHTMLCopyMatchesRenderedTagsAndLineBreaks() async throws {
        let source = "Before <strong>Bold</strong> and <br> after <em>italic</em>."
        let document = try await MarkdownDocument.parse(source)
        let paragraph = try XCTUnwrap(document.blocks.first?.sourceRange)
        XCTAssertEqual(MarkdownSelectionText.copy(paragraph, from: document),
                       "Before Bold and \n after italic.")
    }

    func testNestedCodeBlockPreservesVisibleLinesAndOriginalCoordinates() async throws {
        let source = "> ```swift\n> alpha\n> beta 中文\n> ```\n"
        let document = try await MarkdownDocument.parse(source)
        guard case .quote(let blocks) = document.blocks.first?.content,
              case .code(let displayed, _, let runs) = blocks.first else {
            return XCTFail("Expected nested fenced code in a block quote")
        }
        XCTAssertTrue(displayed.contains("beta 中文"))
        let actual = (source as NSString).range(of: "beta 中文")
        XCTAssertTrue(runs.contains(where: { $0.original == actual }),
                      "Nested markup prefixes must not corrupt code line source positions")
        let copied = MarkdownSelectionText.copy(actual, from: document)
        XCTAssertEqual(copied, "beta 中文")
    }

    func testFencedCodeSecondLineMapsToOriginalContentNotFence() async throws {
        let source = "# Header\r\n\r\n```swift\r\nfirst 🛰️\r\nsecond 中文\r\n```\r\n\r\nAFTER_CODE destination."
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let code = try XCTUnwrap(document.blocks.first {
            if case .code = $0.content { return true }
            return false
        })
        guard case .code(let visible, let language, let runs) = code.content else {
            return XCTFail("Expected native fenced code")
        }
        XCTAssertEqual(language, "swift")
        XCTAssertTrue(visible.contains("first 🛰️") && visible.contains("second 中文"))
        let expected = original.range(of: "second 中文")
        let mapped = runs.first { run in
            (visible as NSString).substring(with: run.displayed).contains("second 中文")
        }
        XCTAssertEqual(mapped?.original, expected,
                       "A code line must map to its original UTF-16 coordinates after CRLF and emoji")
        let final = original.range(of: "AFTER_CODE")
        let selection = NSRange(location: expected.location,
                                length: NSMaxRange(final) - expected.location)
        let copied = MarkdownSelectionText.copy(selection, from: document)
        XCTAssertTrue(copied.contains("second 中文") && copied.contains("AFTER_CODE"), copied)
        XCTAssertFalse(copied.contains("first 🛰️") || copied.contains("```"), copied)
    }

    func testIndentedCodeRemovesStructuralIndentFromVisibleMapping() async throws {
        let source = "    first line\n    second line\n\nafter code"
        let document = try await MarkdownDocument.parse(source)
        guard case .code(let visible, _, let runs) = document.blocks.first?.content else {
            return XCTFail("Expected indented code")
        }
        let expected = (source as NSString).range(of: "second line")
        XCTAssertTrue(visible.contains("second line"))
        XCTAssertTrue(runs.contains(where: { $0.original == expected }))
        let second = NSRange(location: expected.location, length: expected.length)
        XCTAssertEqual(MarkdownSelectionText.copy(second, from: document), "second line")
    }

    func testPartialUTF16SelectionCopiesWholeEmojiAndCombiningGraphemes() async throws {
        let source = "one 🛰️ two 👩‍🚀 and e\u{301}."
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        for grapheme in ["🛰️", "👩‍🚀", "e\u{301}"] {
            let span = original.range(of: grapheme)
            XCTAssertNotEqual(span.location, NSNotFound)
            let partial = NSRange(location: span.location + 1, length: 1)
            XCTAssertEqual(MarkdownSelectionText.copy(partial, from: document), grapheme,
                           "Copying one UTF-16 code unit must not split a rendered grapheme")
        }
    }

    func testCopyRendersEscapedMarkdownAndEntitiesWithoutTheirMarkup() async throws {
        let source = "Before \\*star\\* &amp; after"
        let document = try await MarkdownDocument.parse(source)
        let paragraph = try XCTUnwrap(document.blocks.first?.sourceRange)
        XCTAssertEqual(MarkdownSelectionText.copy(paragraph, from: document),
                       "Before *star* & after")
    }

    func testCopyAcrossStructuresExcludesMarkdownDelimiters() async throws {
        let source = """
            # Heading

            > **Quote** text

            - First
            - Second

            | Key | Value |
            | --- | ----- |
            | A | B |

            ```swift
            let value = 42
            ```
            """
        let document = try await MarkdownDocument.parse(source)
        XCTAssertGreaterThanOrEqual(document.blocks.count, 4)
        let first = try XCTUnwrap(document.blocks.first?.sourceRange)
        let last = try XCTUnwrap(document.blocks.last?.sourceRange)
        let all = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        let copied = MarkdownSelectionText.copy(all, from: document)
        XCTAssertTrue(copied.contains("Heading") && copied.contains("Quote text")
                      && copied.contains("- First\n- Second")
                      && copied.contains("Key\tValue\nA\tB")
                      && copied.contains("let value = 42"), copied)
        XCTAssertFalse(copied.contains("**") || copied.contains("```")
                       || copied.contains("| ---"), copied)
    }
}

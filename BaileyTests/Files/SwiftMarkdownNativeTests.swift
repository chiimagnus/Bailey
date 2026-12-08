import AppKit
import AVFoundation
import Foundation
import ImageIO
import SwiftUI
import SwiftSoup
import UniformTypeIdentifiers
import XCTest
@testable import Bailey

@MainActor
final class SwiftMarkdownNativeTests: XCTestCase {
    func testDocumentReferencesEncodeUnicodeAndExistingEscapesExactlyOnce() async throws {
        let cases = [
            ("GitHub%20README/徽章与统计卡/README.md#确定性原生链接",
             "GitHub README/徽章与统计卡/README.md", "确定性原生链接"),
            ("a%20b/100%.md#part#2", "a b/100%.md", "part#2"),
            ("a%2520b/[中文].md#片%20段", "a%20b/[中文].md", "片 段"),
            ("a%20b/中文.md?q=中文%20word#part", "a b/中文.md", "part"),
            ("a%20b/100%GG.md", "a b/100%GG.md", nil),
            ("file:///tmp/a%20b/中文.md", "/tmp/a b/中文.md", nil),
        ]
        for (source, path, fragment) in cases {
            let url = try XCTUnwrap(MarkdownNavigation.documentURL(source), source)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.path, path, source)
            XCTAssertEqual(components.fragment, fragment, source)
        }
        let remote = try XCTUnwrap(MarkdownNavigation.documentURL("https://例子.com/a%20b/中文?q=中文%20word"))
        XCTAssertEqual(remote.host(percentEncoded: true), "xn--fsqu00a.com")
        XCTAssertEqual(URLComponents(url: remote, resolvingAgainstBaseURL: false)?.query, "q=中文 word")
        let ipv6 = try XCTUnwrap(MarkdownNavigation.documentURL("https://[::1]/a%20b/中文"))
        XCTAssertEqual(ipv6.path, "/a b/中文")

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let correct = root.appending(path: "GitHub README/中文.md")
        let wrong = root.appending(path: "GitHub%20README/中文.md")
        for (file, text) in [(correct, "correct"), (wrong, "wrong")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let resource = PreviewResource(path: root.appending(path: "README.md").path,
                                       directory: root.path, backend: LocalWorkspaceBackend.shared)
        for source in [
            "[Markdown target](GitHub%20README/中文.md#标题)",
            "<a href=\"GitHub%20README/中文.md#标题\">HTML target</a>",
            "![Markdown image](GitHub%20README/中文.md)",
            "<img src=\"GitHub%20README/中文.md\" alt=\"HTML image\">",
        ] {
            let document = try await MarkdownDocument.parse(source)
            let hit = (source as NSString).range(of: "GitHub%20README").location
            let action = try XCTUnwrap(document.navigationIndex.link(at: hit)?.action, source)
            let resolved = try await resource.resolvedNavigation(action)
            XCTAssertEqual(resolved.path, correct.path, source)
            let url = try XCTUnwrap(action.url)
            let data = try await resource.read(url, maxBytes: 1024)
            XCTAssertEqual(data, Data("correct".utf8), source)
        }
        let literal = "https://example.org/a%20b/中文?q=中文%20word" as NSString
        let hit = try XCTUnwrap(MarkdownSourceLink.bare(at: 10, in: literal))
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(hit.action?.url),
                                     resolvingAgainstBaseURL: false)?.path, "/a b/中文")
    }

    func testRealUpstreamReadmesKeepTheirHeadingsAndOriginalBytes() async throws {
        guard let root = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Requires the real GitHub README acceptance workspace")
        }
        let project = URL(fileURLWithPath: root).appending(path: "工作区综合验收/项目")
        let github = project.appending(path: "GitHub README")
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: github.appending(path: "sources.json"))) as? [[String: Any]])
        XCTAssertEqual(records.count, 6)
        for item in records {
            let repo = try XCTUnwrap(item["repo"] as? String)
            let readme = try XCTUnwrap(item["readme"] as? String)
            let url = github.appending(path: repo.replacingOccurrences(of: "/", with: "--")).appending(path: readme)
            let bytes = try Data(contentsOf: url)
            let source = try XCTUnwrap(String(data: bytes, encoding: .utf8), repo)
            let document = try await MarkdownDocument.parse(source)
            XCTAssertGreaterThan(document.blocks.count, 10, repo)
            XCTAssertFalse(document.headingOutline.isEmpty, repo)
            let title = try XCTUnwrap(document.headingOutline.first?.title, repo)
            XCTAssertFalse(title.isEmpty, repo)
            let hits = await MarkdownSelectionText.find(title, in: document)
            XCTAssertGreaterThan(hits?.count ?? 0, 0, repo)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            print("GITHUB_README \(repo) bytes=\(bytes.count) blocks=\(document.blocks.count) headings=\(document.headingOutline.count)")
        }
        let report = project.appending(path: "报告/审查报告.md")
        let original = try Data(contentsOf: report)
        let file = FileTab(path: report.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let reader = UUID()
        defer { file.releaseMarkdown(reader); file.retireContent() }
        try await file.waitForText()
        XCTAssertTrue(file.setFilePreview(true))
        await file.retainMarkdown(reader)?.value
        let document = try XCTUnwrap(file.currentMarkdownSnapshot?.document)
        let raw = file.text as NSString
        let expression = #"\sigma(t)=\frac{F(t)}{A},\qquad \int_0^T \sigma(t)\,dt"#
        let expected = raw.range(of: "$$\n\(expression)\n$$")
        XCTAssertNotEqual(expected.location, NSNotFound)
        let index = try XCTUnwrap(document.sourceIndex.block(containing: expected))
        guard case .mathBlock(let latex, let span) = document.blocks[index].content else {
            return XCTFail("The report's display math was folded into the preceding prose")
        }
        XCTAssertEqual(latex, expression)
        XCTAssertEqual(span, expected)
        let formula = ImageRenderer(content: MarkdownFormulaView(latex: latex, display: true, source: span).fixedSize())
        let pixels = try XCTUnwrap(formula.cgImage)
        XCTAssertGreaterThan(pixels.height, 22)
        var diagramLines: [Int] = []
        for block in document.blocks {
            guard case .mermaid(let source, let line, _) = block.content else { continue }
            let rendered = await MarkdownMermaid.image(source, theme: MarkdownMermaid.theme(dark: false))
            XCTAssertEqual(rendered == nil, source.contains("InvalidDiagramTarget"))
            diagramLines.append(line)
        }
        XCTAssertEqual(diagramLines.count, 2)
        print("REPORT_PREVIEW line=\(document.blocks[index].line) utf16=\(expected) canvas=\(pixels.width)x\(pixels.height) mermaidLines=\(diagramLines)")
        func offset(in passage: String) -> Int {
            let range = raw.range(of: passage)
            XCTAssertNotEqual(range.location, NSNotFound, passage)
            return range.location == NSNotFound ? NSNotFound
                : range.location + (passage as NSString).range(of: "Audit").location
        }
        func offsets(_ matches: MarkdownSelectionText.FindResults) -> [Int] {
            (0..<matches.count).map { matches.sourceRanges(at: $0).first?.location ?? NSNotFound }
        }
        // The visible YAML table contributes one additional match before the body.
        let visible = [
            "title: AuditNeedle", "**Audit**Needle", "**AuditNeedle**", "<b>AuditNeedle</b>",
            "| AuditNeedle |", "# AuditNeedle", "最终 AuditNeedle", "初始可见的 AuditNeedle", "[^复核]: AuditNeedle",
        ].map(offset(in:))
        let findResult = await MarkdownSelectionText.find("AuditNeedle", in: document)
        let find = try XCTUnwrap(findResult)
        XCTAssertEqual(offsets(find), visible)

        let closed = raw.range(of: "<details><summary>闭合的内部备注</summary>")
        XCTAssertNotEqual(closed.location, NSNotFound)
        let opening = NSRange(location: closed.location, length: "<details>".utf16.count)
        let key = MarkdownHTML.DetailIdentity.source(opening)
        XCTAssertTrue(document.detailIdentities.contains(key))
        let expandedResult = await MarkdownSelectionText.find("AuditNeedle", in: document, details: [key: true])
        let expanded = try XCTUnwrap(expandedResult)
        XCTAssertEqual(offsets(expanded).sorted(), (visible + [offset(in: "<p>AuditNeedle 隐藏文本")]).sorted())
        for target in ["WideTableTarget", "WideCodeTarget", "WidePreTarget"] {
            let result = await MarkdownSelectionText.find(target, in: document)
            XCTAssertEqual(result?.count, 1, target)
        }
        XCTAssertEqual(try Data(contentsOf: report), original)
    }

    func testGFMPipeTableKeepsLiteralCaretsAndEmptyCells() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            for prefix in ["", "> ", "    "] {
                let lines = [
                    "| 中文 🧪 | B | C |", "| :--- | :---: | ---: |",
                    "| one || three |", "| ^ | \" | end |",
                    "| x | ^ | z |", "|^|^|^|", "| \\^ | `^` | ^^ |"
                ]
                let opening = prefix == "    " ? ["- intro", ""] : []
                let source = (["\u{FEFF}---", "title: table", "---", ""] + opening
                              + lines.map { prefix + $0 }).joined(separator: ending)
                let document = try await MarkdownDocument.parse(source)
                let firstBodyLine = opening.isEmpty ? lines[0] : "intro"
                let location = (source as NSString).range(of: firstBodyLine).location
                let body = try XCTUnwrap(document.sourceIndex.block(atUTF16Offset: location))
                let content = document.blocks[body].content
                let table: MarkdownNativeBlock
                switch content {
                case .quote(let children): table = try XCTUnwrap(children.first)
                case .list(_, _, let items): table = try XCTUnwrap(items.first?.blocks.last)
                default: table = content
                }
                guard case .table(let head, let rows, let alignments) = table else {
                    return XCTFail("Expected GFM table: \(content)")
                }
                XCTAssertEqual(head.count, 3)
                XCTAssertEqual(alignments, [.leading, .center, .trailing])
                XCTAssertEqual(rows.count, 5)
                XCTAssertTrue(rows.allSatisfy { $0.count == 3 })
                XCTAssertTrue(rows[0][1].isEmpty)
                let original = source as NSString
                for row in [rows[1][0], rows[2][1]] + rows[3] {
                    guard row.count == 1, case .text("^", let range?) = row.first else {
                        XCTFail("A literal caret must be preserved, not a row-span marker: \(row)")
                        continue
                    }
                    XCTAssertEqual(original.substring(with: range), "^")
                    XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), "^")
                }
                XCTAssertEqual(rows[4].map { String(describing: $0).contains("^") }, [true, true, true])
            }
        }
    }

    func testLinkNodesRetainOriginalMarkdownAndHTMLTokens() async throws {
        let source = "\u{FEFF}---\r\ntitle: 中文 🧪\r\n---\r\n\r\n前 [same](one.md) <a href=\"two.md\">same</a> [same][ref]\r\n\r\n[ref]: three.md"
        let document = try await MarkdownDocument.parse(source)
        let location = (source as NSString).range(of: "前 [same]").location
        let body = try XCTUnwrap(document.sourceIndex.block(atUTF16Offset: location))
        guard case .paragraph(let inline) = document.blocks[body].content else {
            return XCTFail("Missing link paragraph")
        }
        let links = inline.compactMap { item -> (String, NSRange)? in
            guard case .link(let target, _, source: let range?) = item else { return nil }
            return (target, range)
        }
        XCTAssertEqual(links.map(\.0), ["one.md", "two.md", "three.md"])
        XCTAssertEqual(links.map { (source as NSString).substring(with: $0.1) },
                       ["[same](one.md)", "<a href=\"two.md\">", "[same][ref]"])
    }

    func testSourceNavigationIndexUsesResolvedASTAndExactOriginalTokens() async throws {
        let source = "前🧪 [same](one.md) [same][ref] [ref][] [ref] [![image](图.png)](outer.md) <a href=\"two.md\">label</a> https://example.org/word $a.b$\n\n[ref]: three.md"
        let document = try await MarkdownDocument.parse(source)
        let text = source as NSString
        let cases: [(String, String)] = [
            ("[same](one.md)", "one.md"), ("[same][ref]", "three.md"),
            ("[ref][]", "three.md"), ("![image](图.png)", "%E5%9B%BE.png"),
            ("outer.md", "outer.md"), ("href=\"two.md\"", "two.md"),
            ("https://example.org/word", "https://example.org/word")
        ]
        for (token, destination) in cases {
            let range = text.range(of: token)
            let match = try XCTUnwrap(document.navigationIndex.link(at: range.location + range.length / 2), token)
            XCTAssertEqual(match.action?.url?.absoluteString, destination, token)
            XCTAssertTrue(NSIntersectionRange(match.range, range).length > 0, token)
        }
        let math = text.range(of: "$a.b$")
        XCTAssertNotNil(document.navigationIndex.link(at: math.location + 2))
        XCTAssertNil(document.navigationIndex.candidate(at: math.location + 2, in: text)?.action)
        XCTAssertNil(document.navigationIndex.link(at: text.range(of: "前").location))
        let outer = text.range(of: "outer.md").location
        let inner = text.range(of: "![image]").location + 2
        let outerHit = try XCTUnwrap(document.navigationIndex.candidate(at: outer, in: text))
        XCTAssertTrue(NSLocationInRange(inner, outerHit.range))
        XCTAssertNotEqual(document.navigationIndex.candidate(at: inner, in: text), outerHit)
    }

    func testNestedDisplayMathDoesNotBecomeSourceFileNavigation() async throws {
        let source = "> $$file.txt$$\n\n- Math\n\n  ```math\n  other.txt\n  ```"
        let document = try await MarkdownDocument.parse(source)
        for token in ["file.txt", "other.txt"] {
            let offset = (source as NSString).range(of: token).location
            let match = try XCTUnwrap(document.navigationIndex.link(at: offset), token)
            XCTAssertNil(match.action, token)
        }
    }

    func testMarkdownNumericFileLocationIsNotAnArbitraryURIScheme() async throws {
        for source in ["[Guide](Guide.md:2:3)", "[Guide][ref]\n\n[ref]: <Guide.md:2:3>",
                       "<p><a href='Guide.md:2:3'>Guide</a></p>"] {
            let document = try await MarkdownDocument.parse(source)
            let range = (source as NSString).range(of: "Guide")
            let hit = try XCTUnwrap(document.navigationIndex.link(at: range.location), source)
            let url = try XCTUnwrap(hit.action?.url, source)
            XCTAssertNil(url.scheme, source)
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, "./Guide.md:2:3")
        }
    }

    func testSourceLocationsUseOriginalUTF16Positions() throws {
        let input = "a\r\n🧪bc\r\n" as NSString
        XCTAssertEqual(MarkdownFileLocation(line: 2, column: 3).offset(in: input), 5)
        XCTAssertNil(MarkdownFileLocation(line: 2, column: 2).offset(in: input))
        XCTAssertNil(MarkdownFileLocation(line: 0, column: 1).offset(in: input))
        XCTAssertNil(MarkdownFileLocation(line: 2, column: 6).offset(in: input))
        XCTAssertEqual(MarkdownFileLocation(line: 3, column: 1).offset(in: input), input.length)
        for invalid in ["a.txt:0", "a.txt:-1:2", "a.txt:1:0", "a.txt:9999999999999999999999"] {
            XCTAssertNil(MarkdownFileLocation.split(invalid), invalid)
        }
    }

    func testGFMAutolinkSpecificationExamplesRetainExactSourceRanges() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let spec = try String(contentsOf: root.appendingPathComponent(
            "Vendor/swift-cmark/test/autolink-spec.txt"
        ), encoding: .utf8)
        let marker = String(repeating: "`", count: 32)
        let examples = spec.components(separatedBy: marker + " example autolink\n").dropFirst()
        XCTAssertEqual(examples.count, 11)
        for example in examples {
            let boundary = try XCTUnwrap(example.range(of: "\n.\n"))
            let finish = try XCTUnwrap(example.range(of: "\n" + marker, range: boundary.upperBound..<example.endIndex))
            let source = String(example[..<boundary.lowerBound])
            let html = String(example[boundary.upperBound..<finish.lowerBound])
            let expected = try SwiftSoup.parseBodyFragment(html).select("a").array()
            let document = try await MarkdownDocument.parse(source)
            var links: [(String, String, NSRange?)] = []
            for block in document.blocks {
                guard case .paragraph(let nodes) = block.content else { continue }
                links += nativeLinks(nodes)
            }
            XCTAssertEqual(links.map(\.0), try expected.map { try $0.attr("href") }, source)
            XCTAssertEqual(links.map(\.1), try expected.map { try $0.text() }, source)
            for (_, label, range) in links {
                let token = try XCTUnwrap(range, source)
                XCTAssertEqual((source as NSString).substring(with: token), label, source)
            }
        }
    }

    func testGFMAutolinksKeepExplicitLinksCodeAndOriginalEntityTokens() async throws {
        let source = "\u{FEFF}---\r\ntitle: 测试\r\n---\r\n\r\n前🧪 **www&#46;example.com** a&#64;b.c www.example.com [www.example.com](one.md) <a href=\"two.md\">www.example.com</a> `www.example.com` www.invalid._host.com x@y.123."
        let document = try await MarkdownDocument.parse(source)
        let location = (source as NSString).range(of: "前🧪 **www").location
        let body = try XCTUnwrap(document.sourceIndex.block(atUTF16Offset: location))
        guard case .paragraph(let nodes) = document.blocks[body].content else {
            return XCTFail("Missing GFM paragraph")
        }
        let links = nativeLinks(nodes)
        XCTAssertEqual(links.map(\.0), [
            "http://www.example.com", "mailto:a@b.c", "http://www.example.com", "one.md", "two.md"
        ])
        XCTAssertEqual(try links.map {
            (source as NSString).substring(with: try XCTUnwrap($0.2))
        }, ["www&#46;example.com", "a&#64;b.c", "www.example.com", "[www.example.com](one.md)", "<a href=\"two.md\">"])
        let entityLink = try XCTUnwrap(links.first?.2)
        XCTAssertEqual(MarkdownSelectionText.copy(entityLink, from: document), "www.example.com")
    }

    func testAutolinkLiteralPunctuationPrecedesInlineFormattingAndMath() async throws {
        let source = "See https://example.org/a_*b*_c and https://example.org/$name$ then $x+y$. **https://example.org/a_b** <a href=\"guide.md\">https://example.org/a**b**c</a> https://example.org/a&amp;b."
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let nodes) = document.blocks.first?.content else { return XCTFail("Missing paragraph") }
        let links = nativeLinks(nodes)
        XCTAssertEqual(links.map(\.0), [
            "https://example.org/a_*b*_c", "https://example.org/$name$", "https://example.org/a_b",
            "guide.md", "https://example.org/a&amp;b"
        ])
        XCTAssertEqual(links.map(\.1), [
            "https://example.org/a_*b*_c", "https://example.org/$name$", "https://example.org/a_b",
            "https://example.org/a**b**c", "https://example.org/a&amp;b"
        ])
        XCTAssertEqual(nodes.compactMap { node -> String? in
            if case .math(let latex, _, _) = node { return latex }
            return nil
        }, ["x+y"])
        for (_, label, range) in links where label != "https://example.org/a**b**c" {
            XCTAssertEqual((source as NSString).substring(with: try XCTUnwrap(range)), label)
        }
        XCTAssertEqual(MarkdownSelectionText.copy(NSRange(location: 0, length: source.utf16.count), from: document),
            "See https://example.org/a_*b*_c and https://example.org/$name$ then x+y. https://example.org/a_b https://example.org/a**b**c https://example.org/a&amp;b.")
    }

    func testAutolinksDoNotRewriteDisplayMathOrStructuralDelimiters() async throws {
        let source = """
            # www.example.com

            > www.example.com

            - a@b.c

            | Website | Mail |
            | --- | --- |
            |www.example.com|a@b.c|

            $$
            \\text{www.example.com}
            $$
            """
        let document = try await MarkdownDocument.parse(source)
        guard case .heading(_, let title, _) = document.blocks.first?.content,
              case .quote(let quoted) = document.blocks.dropFirst().first?.content,
              case .paragraph(let quotation) = quoted.first,
              case .list(_, _, let items) = document.blocks.dropFirst(2).first?.content,
              case .paragraph(let list) = items.first?.blocks.first,
              case .table(_, let rows, _) = document.blocks.dropFirst(3).first?.content,
              case .mathBlock(let formula, _) = document.blocks.last?.content else {
            return XCTFail("Autolinking changed the Markdown structure: \(document.blocks)")
        }
        XCTAssertEqual(nativeLinks(title).map(\.0), ["http://www.example.com"])
        XCTAssertEqual(nativeLinks(quotation).map(\.0), ["http://www.example.com"])
        XCTAssertEqual(nativeLinks(list).map(\.0), ["mailto:a@b.c"])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.count, 2)
        XCTAssertEqual(nativeLinks(rows[0][0]).map(\.0), ["http://www.example.com"])
        XCTAssertEqual(nativeLinks(rows[0][1]).map(\.0), ["mailto:a@b.c"])
        XCTAssertEqual(formula, "\\text{www.example.com}")
    }

    func testRepeatedAutolinksKeepLinearSourceProjection() async throws {
        let unit = "中文🧪 e\u{301} www.example.com/p(a). a@b.c "
        let clock = ContinuousClock()
        var times: [Duration] = []
        for count in [2_500, 5_000, 10_000] {
            let source = String(repeating: unit, count: count)
            let start = clock.now
            let document = try await MarkdownDocument.parse(source)
            guard case .paragraph(let nodes) = document.blocks.first?.content else {
                return XCTFail("Missing long paragraph")
            }
            let links = nativeLinks(nodes)
            XCTAssertEqual(links.count, count * 2)
            let original = source as NSString
            for (_, label, sourceRange) in links {
                XCTAssertEqual(original.substring(with: try XCTUnwrap(sourceRange)), label)
            }
            times.append(start.duration(to: clock.now))
            print("MARKDOWN_AUTOLINKS_\(count * 2) elapsed=\(times.last!)")
        }
        XCTAssertLessThan(times[2], times[0] * 6 + .milliseconds(250),
                          "Four times as many source tokens must not approach quadratic work")
    }

    private func nativeLinks(_ nodes: [MarkdownInline]) -> [(String, String, NSRange?)] {
        nodes.flatMap { node -> [(String, String, NSRange?)] in
            switch node {
            case .link(let destination, let children, let source):
                [(destination, String(MarkdownNativeText.attributed(children).characters), source)]
            case .emphasis(let children), .strong(let children), .strike(let children),
                 .format(_, let children):
                nativeLinks(children)
            default: []
            }
        }
    }

    func testImageNodesRetainDistinctOriginalUTF16RangesInsideOneParagraph() async throws {
        let source = "\u{FEFF}# Images\r\n\r\n前文 🧪 ![First](one.png) 中间 ![Second](two.svg) 末尾。\r\n"
        let document = try await MarkdownDocument.parse(source)
        let paragraph = try XCTUnwrap(document.blocks.first { block in
            if case .paragraph(let inline) = block.content {
                return inline.contains { if case .image = $0 { return true }; return false }
            }
            return false
        })
        guard case .paragraph(let inline) = paragraph.content else {
            return XCTFail("Missing mixed image paragraph")
        }
        let images = inline.compactMap { item -> (String, NSRange)? in
            guard case let .image(_, alt, source: range?) = item else { return nil }
            return (alt, range)
        }
        XCTAssertEqual(images.map(\.0), ["First", "Second"])
        XCTAssertEqual(images.map { (source as NSString).substring(with: $0.1) },
                       ["![First](one.png)", "![Second](two.svg)"])
        XCTAssertLessThan(NSMaxRange(images[0].1), images[1].1.location)
    }

    func testMathTokensRetainExactOriginalUTF16RangesAcrossUnicodeFrontMatterAndFootnotes() async throws {
        let source = "\u{FEFF}---\r\ntitle: Test\r\n---\r\n\r\n# Math\r\n\r\n"
            + "Emoji 🧪 and e\u{301} $x_i+y$ with [^note], plus $a^2$.\r\n\r\n"
            + "[^note]: A definition."
        let document = try await MarkdownDocument.parse(source)
        let paragraph = try XCTUnwrap(document.blocks.first { block in
            if case .paragraph(let inline) = block.content {
                return inline.contains { if case .math = $0 { return true }; return false }
            }
            return false
        })
        guard case .paragraph(let inline) = paragraph.content else {
            return XCTFail("Expected math paragraph")
        }
        let math = inline.compactMap { item -> (String, NSRange)? in
            guard case let .math(latex, display: false, source: range?) = item else { return nil }
            return (latex, range)
        }
        XCTAssertEqual(math.map(\.0), ["x_i+y", "a^2"])
        XCTAssertEqual(math.map { (source as NSString).substring(with: $0.1) },
                       ["$x_i+y$", "$a^2$"])
    }

    func testFootnotesRemainVisibleOutsideLastCollapsedHeading() async throws {
        let source = """
            # Chapter

            The body has a reference[^note].

            HIDDEN_CHAPTER_BODY

            [^note]: The final footnote must remain accessible.
            """
        let document = try await MarkdownDocument.parse(source)
        let heading = try XCTUnwrap(document.headingOutline.first)
        let collapsed: Set<MarkdownDocument.HeadingIdentity> = [heading.identity]
        let footnoteIndex = try XCTUnwrap(document.blocks.firstIndex {
            $0.anchor == "fn-note"
        })
        let visible = document.visibleBlockIndices(collapsed: collapsed)
        XCTAssertTrue(visible.contains(heading.blockIndex))
        XCTAssertTrue(visible.contains(footnoteIndex),
                      "The global footnote area must not be treated as part of the last folded chapter")
        XCTAssertTrue(visible.contains(footnoteIndex - 1),
                      "The global footnote separator must stay visible")
        XCTAssertTrue(document.collapsedAncestors(of: footnoteIndex, collapsed: collapsed).isEmpty)
        XCTAssertTrue(MarkdownSelectionText.copy(
            try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document, collapsed: collapsed)),
            from: document, collapsed: collapsed
        ).contains("The final footnote must remain accessible."))
    }

    func testFootnoteAnchorsKeepEveryReferenceAndDoNotStealUserFragments() async throws {
        let source = """
            # fn-ref

            <a name="fnref-ref"></a>

            First 🧪[^ref] and second[^ref].

            # Later

            Third[^ref].

            [^ref]: Definition.
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let heading = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-ref"))
        XCTAssertEqual(document.blocks[heading.blockIndex].line, 1)
        let custom = try XCTUnwrap(document.navigationIndex.anchorTarget("fnref-ref"))
        XCTAssertEqual(custom.source.map { original.substring(with: $0) }, "<a name=\"fnref-ref\">")
        let definition = try XCTUnwrap(document.blocks.last)
        XCTAssertEqual(definition.anchor, "fn-ref-1")
        for (fragment, label) in [
            ("fnref-ref-1", "First 🧪"), ("fnref-ref-2", "second"), ("fnref-ref-3", "Third")
        ] {
            let target = try XCTUnwrap(document.navigationIndex.anchorTarget(fragment), fragment)
            let range = try XCTUnwrap(target.source)
            XCTAssertEqual(original.substring(with: range), "[^ref]")
            XCTAssertTrue(original.substring(to: range.location).hasSuffix(label))
            XCTAssertEqual(document.sourceIndex.block(containing: range), target.blockIndex)
        }
        XCTAssertNil(document.navigationIndex.anchorTarget("bailey-return:0"))
        XCTAssertNil(document.navigationIndex.anchorTarget("bailey-note:ref"))
    }

    func testFootnoteDefinitionHasReturnLinksToEverySourceReference() async throws {
        let source = """
            # Citation

            中文 🛰️ sentence with first[^ref] and second[^ref].

            A separate paragraph.

            [^ref]: Footnote definition.
            """
        let document = try await MarkdownDocument.parse(source)
        let footnote = try XCTUnwrap(document.blocks.first { $0.anchor == "fn-ref" })
        guard case .list(ordered: true, start: 1, items: let items) = footnote.content,
              case .paragraph(let inlines)? = items.first?.blocks.last else {
            return XCTFail("Footnote definitions need native return links")
        }
        let back = inlines.compactMap { node -> MarkdownFootnoteLink? in
            guard case .footnote(let link, _) = node else { return nil }
            return link
        }
        XCTAssertEqual(back, [.backlink(name: .init("ref"), occurrence: 1), .backlink(name: .init("ref"), occurrence: 2)])
        let rendered = MarkdownNativeText.attributed(inlines, fragments: document.footnoteFragments)
        let targets = Set(rendered.runs.compactMap { $0.link?.fragment })
        XCTAssertEqual(targets, ["fnref-ref", "fnref-ref-2"])
        XCTAssertTrue(String(rendered.characters).hasSuffix(" ↩ ↩2"))
        let sourceText = source as NSString
        let first = sourceText.range(of: "[^ref]")
        let second = sourceText.range(of: "[^ref]", options: [],
                                      range: NSRange(location: NSMaxRange(first),
                                                     length: sourceText.length - NSMaxRange(first)))
        XCTAssertEqual(document.navigationIndex.anchorTarget("fnref-ref")?.source, first)
        XCTAssertEqual(document.navigationIndex.anchorTarget("fnref-ref-2")?.source, second)
        XCTAssertTrue(rendered.runs.contains { run in
            run.link?.fragment == "fnref-ref-2" && (run.baselineOffset ?? 0) > 2
        })
    }

    func testHeadingOutlineKeepsOrderDepthAndUniqueAnchors() async throws {
        let source = """
            # Root

            Intro.

            ## Second **bold**

            - Nested

            ### Deep

            Body.

            ## Second **bold**

            Repeated.

            # Final

            End.
            """
        let document = try await MarkdownDocument.parse(source)
        let outline = document.headingOutline
        XCTAssertEqual(outline.map(\.title), ["Root", "Second bold", "Deep", "Second bold", "Final"])
        XCTAssertEqual(outline.map(\.level), [1, 2, 3, 2, 1])
        XCTAssertEqual(outline.map(\.anchor),
                       ["root", "second-bold", "deep", "second-bold-1", "final"])
        XCTAssertEqual(Set(outline.map(\.identity)).count, 5)
        XCTAssertTrue(outline.allSatisfy { $0.blockIndex < document.blocks.count })
    }

    func testGitHubUnicodeSlugsAndNestedCustomAnchorIndex() async throws {
        // Actual GitHub /markdown/raw rendering: normalization is not folded,
        // only ASCII spaces become hyphens, ZWJ and combining marks remain.
        let source = """
            # é

            # e\u{301}

            # a\tb\u{00A0}c  D_+

            # 👩‍🚀

            # ²Ⅲ 3

            # [Visible](guide.md) ![Alt](image.png) `code` $x^2$

            <a name="exact:ID" id="Other"></a>

            <h2 id="own">HTML heading</h2>

            > ## HTML heading

            <details>
            <summary>Outer</summary>

            <details>
            <summary>Inner</summary>

            ## HTML heading

            <a name="hidden-anchor"></a>

            Target body.

            </details>

            </details>

            # HTML heading
            """
        let document = try await MarkdownDocument.parse(source)
        let expected = ["é", "e\u{301}", "abc--d_", "\u{200D}", "ⅲ-3",
                        "visible--code-x2", "html-heading", "html-heading-1",
                        "html-heading-2", "html-heading-3"]
        XCTAssertEqual(document.headingOutline.map { Data($0.anchor.utf8) },
                       expected.map { Data($0.utf8) })
        XCTAssertNotEqual(document.navigationIndex.anchorTarget("é")?.blockIndex,
                          document.navigationIndex.anchorTarget("e\u{301}")?.blockIndex)
        let original = source as NSString
        for (name, token) in [("exact:ID", "<a name=\"exact:ID\" id=\"Other\">"),
                              ("Other", "<a name=\"exact:ID\" id=\"Other\">"),
                              ("own", "<h2 id=\"own\">"),
                              ("hidden-anchor", "<a name=\"hidden-anchor\">")] {
            let target = try XCTUnwrap(document.navigationIndex.anchorTarget(name), name)
            let range = try XCTUnwrap(target.source, name)
            XCTAssertEqual(original.substring(with: range), token)
        }
        XCTAssertNil(document.navigationIndex.anchorTarget("other"), "Custom anchors are case-sensitive")
        XCTAssertFalse(document.headingOutline.contains { $0.anchor == "hidden-anchor" })
        let nested = try XCTUnwrap(document.navigationIndex.anchorTarget("html-heading-2"))
        XCTAssertEqual(nested.disclosures.count, 2)
        XCTAssertEqual(nested.source.map { original.substring(with: $0) }, "## HTML heading")
        XCTAssertEqual(document.navigationIndex.anchorTarget("hidden-anchor")?.disclosures.count, 2)
        XCTAssertNil(document.navigationIndex.anchorTarget("missing"))
        XCTAssertEqual(document.headingOutline.filter(\.isRoot).count, 7)
    }

    func testRepeatedHeadingAnchorsPreserveSuffixCollisionsWithoutQuadraticWork() async throws {
        let headingCount = 6_000
        let clock = ContinuousClock()
        let uniqueSource = (0..<headingCount).map { "## Summary \($0)\n\n" }.joined()
        let uniqueStarted = clock.now
        let unique = try await MarkdownDocument.parse(uniqueSource)
        let uniqueElapsed = uniqueStarted.duration(to: clock.now)
        XCTAssertEqual(unique.headingOutline.count, headingCount)

        let repeatedSource = "# Summary-1\n\n"
            + String(repeating: "## Summary\n\n", count: headingCount)
            + "# Summary-2\n\n# Summary-2\n"
        let repeatedStarted = clock.now
        let repeated = try await MarkdownDocument.parse(repeatedSource)
        let repeatedElapsed = repeatedStarted.duration(to: clock.now)
        let anchors = repeated.headingOutline.map(\.anchor)
        XCTAssertEqual(anchors.count, headingCount + 3)
        XCTAssertEqual(Set(anchors).count, anchors.count)
        XCTAssertEqual(Array(anchors.prefix(4)), ["summary-1", "summary", "summary-2", "summary-3"])
        XCTAssertEqual(Array(anchors.suffix(3)), ["summary-6000", "summary-2-1", "summary-2-2"])
        print("MARKDOWN_ANCHORS_6000 unique=\(uniqueElapsed) repeated=\(repeatedElapsed)")
        XCTAssertLessThan(repeatedElapsed, uniqueElapsed * 8 + .milliseconds(250),
                          "Repeated text should not make anchor allocation quadratic")
    }

    func testCollapsedHeadingHidesDescendantsAndRestoresNestedCollapse() async throws {
        let source = """
            # Root

            Root body.

            ## Branch

            Visible when expanded.

            ### Leaf

            Leaf body.

            ## Next

            Next body.

            # Tail

            Tail body.
            """
        let document = try await MarkdownDocument.parse(source)
        let outline = document.headingOutline
        XCTAssertEqual(outline.count, 5)
        let hiddenWithBranch = document.visibleBlockIndices(
            collapsed: [outline[1].identity]
        )
        let visibleTitles = hiddenWithBranch.compactMap { index -> String? in
            guard case .heading = document.blocks[index].content else { return nil }
            return document.headingOutline.first { $0.blockIndex == index }?.title
        }
        XCTAssertEqual(visibleTitles, ["Root", "Branch", "Next", "Tail"])
        XCTAssertFalse(hiddenWithBranch.contains(outline[2].blockIndex),
                       "Nested heading must become hidden with its ancestor")
        let nested = document.visibleBlockIndices(collapsed: [
            outline[0].identity, outline[2].identity,
        ])
        XCTAssertEqual(nested, [outline[0].blockIndex, outline[4].blockIndex,
                               document.blocks.count - 1],
                       "Collapsing a root hides all descendants, but not subsequent sibling roots")
        let restored = document.visibleBlockIndices(collapsed: [outline[2].identity])
        XCTAssertTrue(restored.contains(outline[1].blockIndex))
        XCTAssertTrue(restored.contains(outline[2].blockIndex))
        XCTAssertFalse(restored.contains(outline[2].blockIndex + 1),
                       "Previously folded child retains its own collapsed state")
        XCTAssertEqual(document.collapsedAncestors(
            of: outline[2].blockIndex, collapsed: [outline[0].identity, outline[2].identity]
        ), [outline[0].identity], "Navigation to a folded heading reveals its parents only")
        XCTAssertEqual(document.collapsedAncestors(
            of: outline[2].blockIndex + 1,
            collapsed: [outline[0].identity, outline[2].identity]
        ), [outline[0].identity, outline[2].identity],
        "Navigation to a folded descendant reveals the entire ancestor chain")
    }

    func testCollapsedHeadingIdentityFollowsSourceEditsButExpiresWhenDeleted() {
        let heading = MarkdownDocument.HeadingIdentity(offset: 42, anchor: "example")
        XCTAssertEqual(heading.moved(by: NSRange(location: 7, length: 5), delta: 5)?.offset, 47)
        XCTAssertEqual(heading.moved(by: NSRange(location: 7, length: 0), delta: -5)?.offset, 37)
        XCTAssertNil(heading.moved(by: NSRange(location: 40, length: 4), delta: -1))
        XCTAssertEqual(heading.moved(by: NSRange(location: 45, length: 3), delta: 0)?.offset, 42)
        XCTAssertEqual(heading.moved(by: NSRange(location: 42, length: 2), delta: 2)?.offset, 44)
    }

    func testEmptyOutlineAndNonheadingBlocksRemainVisible() async throws {
        let document = try await MarkdownDocument.parse("Just a paragraph.\n\n- item\n")
        XCTAssertTrue(document.headingOutline.isEmpty)
        XCTAssertEqual(document.visibleBlockIndices(collapsed: []),
                       Array(document.blocks.indices))
    }

    func testGFMAndNestedContentRetainStructure() async throws {
        let source = """
        # Heading **emphasis**
        ## Heading **emphasis**

        The **strong**, *italic*, ~~struck~~ and [linked](Guide.md) text.

        - [x] Done
        - [ ] Open
          - Child

        4. First
        5. Second

        > A quoted **word**.

        | Left | Right |
        | :--- | ---: |
        | **Bold** | Value |

        ---
        """
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.blocks.count, 8)
        XCTAssertEqual(document.blocks[0].anchor, "heading-emphasis")
        XCTAssertEqual(document.blocks[1].anchor, "heading-emphasis-1")

        guard case let .paragraph(inline) = document.blocks[2].content else {
            return XCTFail("Expected paragraph node")
        }
        XCTAssertTrue(inline.contains { if case .strong = $0 { true } else { false } })
        XCTAssertTrue(inline.contains { if case .emphasis = $0 { true } else { false } })
        XCTAssertTrue(inline.contains { if case .strike = $0 { true } else { false } })
        XCTAssertTrue(inline.contains {
            if case .link("Guide.md", _, _) = $0 { true } else { false }
        })

        guard case let .list(ordered: false, start: _, items) = document.blocks[3].content else {
            return XCTFail("Expected task list")
        }
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].checked, true)
        XCTAssertEqual(items[1].checked, false)
        XCTAssertTrue(items[1].blocks.contains {
            if case .list = $0 { true } else { false }
        })

        guard case let .list(ordered: true, start: start, items: ordered) = document.blocks[4].content else {
            return XCTFail("Expected ordered list")
        }
        XCTAssertEqual(start, 4)
        XCTAssertEqual(ordered.count, 2)

        guard case let .quote(blocks) = document.blocks[5].content else {
            return XCTFail("Expected block quote")
        }
        XCTAssertFalse(blocks.isEmpty)

        guard case let .table(head, rows, alignments) = document.blocks[6].content else {
            return XCTFail("Expected GFM table")
        }
        XCTAssertEqual(head.count, 2)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].count, 2)
        guard case .leading = alignments[0], case .trailing = alignments[1] else {
            return XCTFail("Table alignment not preserved")
        }
        guard case .rule = document.blocks[7].content else {
            return XCTFail("Expected thematic break")
        }
    }

    func testHTMLWhitespaceKeepsOriginalFormattingAndLinkOwnership() async throws {
        let source = "<p>Before  <a href='Guide.md'>Link </a>  <mark>Marked </mark>after <b> bold</b> end </p>"
        let document = try await MarkdownDocument.parse(source)
        guard case .html(let nodes) = document.blocks.first?.content,
              case .paragraph(let children) = nodes.first else {
            return XCTFail("Expected the native HTML paragraph")
        }
        let inline = try XCTUnwrap(MarkdownHTML.nativeInline(children))
        let attributed = MarkdownNativeText.attributed(inline)
        XCTAssertEqual(String(attributed.characters), "Before Link Marked after bold end")
        XCTAssertEqual(attributed.runs.filter { $0.link != nil }.map {
            String(attributed[$0.range].characters)
        }.joined(), "Link ", "External whitespace must not become clickable; internal whitespace stays in the link")
        XCTAssertEqual(attributed.runs.filter { $0.backgroundColor != nil }.map {
            String(attributed[$0.range].characters)
        }.joined(), "Marked ", "A trailing space must not migrate out of the original format")
        XCTAssertEqual(attributed.runs.filter {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }.map { String(attributed[$0.range].characters) }.joined(), "bold")
        let original = source as NSString
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Before  "), from: document), "Before ")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Link "), from: document), "Link ")
        XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "Marked "), from: document), "Marked ")
    }

    func testHTMLMailLinksKeepTheSameNativeActionAsMarkdown() async throws {
        let target = "mailto:research@example.org?subject=Question%20one"
        let cases = [
            ("Before [Contact](" + target + ") after.", false),
            ("Before <a href='" + target + "'>Contact</a> after.", false),
            ("<p>Before <A HREF='" + target + "'>Contact</A> after.</p>", true)
        ]
        for (source, isHTMLBlock) in cases {
            let document = try await MarkdownDocument.parse(source)
            let block = try XCTUnwrap(document.blocks.first?.content)
            let inline: [MarkdownInline]
            if isHTMLBlock {
                guard case .html(let nodes) = block, case .paragraph(let children) = nodes.first else {
                    XCTFail("Expected block HTML: \(source)"); continue
                }
                inline = try XCTUnwrap(MarkdownHTML.nativeInline(children))
            } else {
                guard case .paragraph(let children) = block else {
                    XCTFail("Expected inline paragraph: \(source)"); continue
                }
                inline = children
            }
            let links = nativeLinks(inline)
            XCTAssertEqual(links.map(\.0), [target], source)
            XCTAssertEqual(links.map(\.1), ["Contact"], source)
            let attributed = MarkdownNativeText.attributed(inline)
            XCTAssertEqual(attributed.runs.filter { $0.link != nil }.map {
                $0.link?.absoluteString
            }, [target], source)
        }
    }

    func testHTMLTagCaseDoesNotChangeStaticTreeOrSVGBytes() async throws {
        let tags = ["b", "strong", "i", "em", "cite", "dfn", "var", "s", "del", "strike",
                    "code", "kbd", "tt", "samp", "ins", "u", "sup", "sub", "small", "mark",
                    "span", "abbr", "time", "ruby", "q", "a"]
        for tag in tags {
            let attributes = tag == "a" ? " href='Guide.md'" : ""
            let lower = "<p>Before <\(tag)\(attributes)>word</\(tag)> after.</p>"
            let expected = try XCTUnwrap(MarkdownHTML.parse(lower)).nodes
            for opening in [tag, tag.uppercased()] {
                for closing in [tag, tag.uppercased()] {
                    let input = "<p>Before <\(opening)\(attributes)>word</\(closing)> after.</p>"
                    XCTAssertEqual(try XCTUnwrap(MarkdownHTML.parse(input)).nodes, expected, input)
                }
            }
        }
        for (lower, upper) in [
            ("<p>one<img src='one.svg' alt='图'>two</p>", "<P>one<IMG SRC='one.svg' ALT='图'>two</P>"),
            ("<ul><li>one</li><li>two</li></ul><p>after</p>", "<UL><LI>one</LI><LI>two</LI></UL><P>after</P>"),
            ("<table><tr><td>one</td><td>two</td></tr></table><p>after</p>", "<TABLE><TR><TD>one</TD><TD>two</TD></TR></TABLE><P>after</P>"),
            ("<p><ruby>字<rt>zì</rt><rp>(</rp></ruby> after.</p>", "<P><RUBY>字<RT>zì</RT><RP>(</RP></RUBY> after.</P>"),
            ("<p><a href='first.md' href='second.md'>link</a> after</p>", "<P><A HREF='first.md' href='second.md'>link</A> after</P>"),
            ("<p>before<script>secret</script>after</p>", "<P>before<SCRIPT>secret</SCRIPT>after</P>")
        ] {
            XCTAssertEqual(try XCTUnwrap(MarkdownHTML.parse(upper)).nodes,
                           try XCTUnwrap(MarkdownHTML.parse(lower)).nodes, upper)
        }
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='10' viewBox='0 0 20 10'><defs><linearGradient id='g'><stop offset='0' stop-color='red'/><stop offset='1' stop-color='blue'/></linearGradient></defs><rect width='20' height='10' fill='url(#g)'/></svg>"
        let nodes = try XCTUnwrap(MarkdownHTML.parse(svg)).nodes
        guard case .svg(let xml, _, _) = nodes.first else { return XCTFail("Missing SVG") }
        XCTAssertEqual(xml, svg, "The XML source, including case-sensitive names, is not reserialized HTML")
        let raster = try SVGArtwork.render(Data(xml.utf8))
        XCTAssertGreaterThan(raster.image.width, 0)
    }

    func testUnsupportedHTMLAndMarkdownLinksRemainPlainText() async throws {
        for destination in ["javascript:alert", "file:///etc/passwd", "//other.invalid/a", "custom:run"] {
            for source in ["Before [label](\(destination)) after.",
                           "Before <a href='\(destination)'>label</a> after."] {
                let document = try await MarkdownDocument.parse(source)
                guard case .paragraph(let inline) = document.blocks.first?.content else {
                    return XCTFail(source)
                }
                XCTAssertTrue(nativeLinks(inline).isEmpty, source)
                XCTAssertEqual(String(MarkdownNativeText.attributed(inline).characters), "Before label after.")
            }
        }
    }

    func testNestedStyledLinkPreservesInlineAttributes() async throws {
        let document = try await MarkdownDocument.parse(
            "[**粗体** *斜体* ~~删除~~](docs/guide.md)"
        )
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Expected linked paragraph")
        }
        let attributed = MarkdownNativeText.attributed(inline)
        XCTAssertEqual(String(attributed.characters), "粗体 斜体 删除")
        for (substring, style) in [
            ("粗体", InlinePresentationIntent.stronglyEmphasized),
            ("斜体", .emphasized),
            ("删除", .strikethrough),
        ] {
            guard let run = attributed.runs.first(where: {
                String(attributed[$0.range].characters).contains(substring)
            }) else {
                return XCTFail("Missing styled text: \(substring)")
            }
            XCTAssertTrue(run.inlinePresentationIntent?.contains(style) == true,
                          "Lost \(style) inside Markdown link")
            XCTAssertEqual(run.link?.relativeString, "docs/guide.md")
        }
    }

    func testInlineCodeHasMutedBackgroundInsideAndOutsideLinks() async throws {
        let document = try await MarkdownDocument.parse(
            "Plain `code` and [**bold** `linked`](docs/guide.md)."
        )
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Expected a paragraph")
        }
        let rendered = MarkdownNativeText.attributed(inline)
        let codeRuns = rendered.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        XCTAssertEqual(codeRuns.count, 2)
        for run in codeRuns {
            XCTAssertNotNil(run.backgroundColor, "GitHub inline code needs a muted background")
        }
        XCTAssertEqual(codeRuns.last?.link?.relativeString, "docs/guide.md")
    }

    func testInlineImageRetainsSourceAndUnicodeParagraphText() async throws {
        let document = try await MarkdownDocument.parse(
            "前文 before ![示意图](assets/plot%20one.svg) 后文 after, with [reference](docs/a.md)."
        )
        guard document.blocks.count == 1,
              case let .paragraph(inlines) = document.blocks[0].content else {
            return XCTFail("Mixed image and prose must share one Markdown paragraph")
        }
        XCTAssertTrue(inlines.contains { if case .text(let text, _) = $0 { text.contains("前文 before") } else { false } })
        XCTAssertTrue(inlines.contains { if case .image("assets/plot%20one.svg", "示意图", source: _) = $0 { true } else { false } })
        XCTAssertTrue(inlines.contains { if case .text(let text, _) = $0 { text.contains("后文 after") } else { false } })
        XCTAssertTrue(inlines.contains { if case .link("docs/a.md", _, _) = $0 { true } else { false } })
    }

    func testFencedCodeUsesExistingNativeSyntaxHighlighting() async throws {
        let source = "let answer = 42\nprint(answer)"
        guard let highlighted = await MarkdownCodeText.highlight(source, language: "swift") else {
            return XCTFail("Existing Swift grammar must provide highlighting")
        }
        XCTAssertEqual(String(highlighted.characters), source)
        let rendered = NSAttributedString(highlighted)
        var colored = false
        rendered.enumerateAttribute(.foregroundColor,
                                    in: NSRange(location: 0, length: rendered.length)) { attribute, _, _ in
            if attribute is NSColor { colored = true }
        }
        XCTAssertTrue(colored, "Visible code syntax must actually have token colors")
        let fallback = await MarkdownCodeText.highlight(source, language: "not-a-language")
        XCTAssertNil(fallback, "Unknown language must preserve plain code")
        let oversized = await MarkdownCodeText.highlight(String(repeating: "x", count: 1_048_577),
                                                         language: "swift")
        XCTAssertNil(oversized, "Very large code blocks must not monopolize syntax parsing")
    }

    func testCodeFenceRequestDistinguishesCanonicallyEquivalentSourceBytes() async throws {
        let composed = "func demo() { let title = \"Caf\u{00e9}\"; return }\n"
        let decomposed = "func demo() { let title = \"Cafe\u{0301}\"; return }\n"
        XCTAssertEqual(composed, decomposed, "The ordinary Swift String identity is the negative control")
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        XCTAssertNotEqual(MarkdownCodeText.Request(source: composed, language: "swift"),
                          MarkdownCodeText.Request(source: decomposed, language: "swift"))
        let first = "e\u{0301}\u{0323}"
        let second = "e\u{0323}\u{0301}"
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.utf8.count, second.utf8.count)
        XCTAssertNotEqual(MarkdownCodeText.Request(source: first, language: "swift"),
                          MarkdownCodeText.Request(source: second, language: "swift"))

        let expected = SyntaxHighlightCoordinator.themeColor(for: "keyword.return", theme: SyntaxHighlighting.theme)
        for (source, units, bytes) in [(composed, 34, 35), (decomposed, 35, 36)] {
            let result = await MarkdownCodeText.highlight(source, language: "swift")
            let painted = NSAttributedString(try XCTUnwrap(result))
            XCTAssertEqual(Array(painted.string.utf8), Array(source.utf8))
            XCTAssertEqual((source as NSString).range(of: "return").location, units)
            XCTAssertEqual(source.range(of: "return").map { source[..<$0.lowerBound].utf8.count }, bytes)
            var effective = NSRange()
            XCTAssertEqual(painted.attribute(.foregroundColor, at: units, effectiveRange: &effective) as? NSColor,
                           expected)
            XCTAssertEqual(effective, NSRange(location: units, length: 6))
        }
    }

    func testCodeFenceKeepsSameSyntaxRequestWhenOnlySourceMappingMoves() async throws {
        let fence = "\n\n```swift\nlet count = 42\n```\n"
        let left = try await MarkdownDocument.parse("Before." + fence)
        let right = try await MarkdownDocument.parse("Before. More." + fence)
        func code(in document: MarkdownDocument) throws -> (MarkdownCodeText.Request, MarkdownSourceRun) {
            let block = try XCTUnwrap(document.blocks.dropFirst().first)
            guard case .code(let text, let language, let runs) = block.content else {
                XCTFail("Fixture did not produce its expected native code block")
                return (.init(source: "", language: nil), .init(displayed: .init(), original: .init()))
            }
            return (.init(source: text, language: language), try XCTUnwrap(runs.first))
        }
        let (previous, oldMap) = try code(in: left)
        let (current, newMap) = try code(in: right)
        XCTAssertEqual(previous, current, "Changing an unrelated paragraph should not restart this block’s task")
        XCTAssertEqual(oldMap.displayed, newMap.displayed)
        XCTAssertEqual(newMap.original.location - oldMap.original.location, " More.".utf16.count)
    }

    func testReadingFenceUsesEmbeddedGrammarInItsExactSourceCoordinates() async throws {
        let source = "<script>const result = \"中文 👋\";</script>\n<style>.item { width: 42px; }</style>"
        let rendered = await MarkdownCodeText.highlight(source, language: "html")
        let highlighted = NSAttributedString(try XCTUnwrap(rendered))
        let original = source as NSString
        XCTAssertEqual(Array(highlighted.string.utf8), Array(source.utf8))
        func color(_ word: String) -> NSColor? {
            highlighted.attribute(.foregroundColor, at: original.range(of: word).location,
                                  effectiveRange: nil) as? NSColor
        }
        let theme = SyntaxHighlighting.theme
        XCTAssertEqual(color("const"), SyntaxHighlightCoordinator.themeColor(for: "keyword", theme: theme))
        XCTAssertEqual(color("中文"), SyntaxHighlightCoordinator.themeColor(for: "string", theme: theme))
        XCTAssertNotNil(color("42px"), "The HTML style element is an actual CSS source layer")
        XCTAssertNotEqual(color("42px"), theme["plain"])
    }

    func testNativeMathProjectionExcludesCodeAndEscapedDollars() async throws {
        let tick = String(Character(UnicodeScalar(96)!))
        let fence = String(repeating: tick, count: 3)
        let source = [
            "Inline formula $E=mc^2$ and currency \\$5, then another $a+b$.",
            "",
            "$$\\frac{1}{2} + \\sqrt{2}$$",
            "",
            "$$",
            "\\sum_{i=1}^{n} x_i",
            "$$",
            "",
            fence + "text",
            "$must_not_render$",
            fence,
            "",
            "Literal code " + tick + "$x$" + tick + " and an unclosed $oops.",
        ].joined(separator: "\n")
        let document = try await MarkdownDocument.parse(source)
        XCTAssertGreaterThanOrEqual(document.blocks.count, 5)
        guard case let .paragraph(inline) = document.blocks[0].content else {
            return XCTFail("Expected formula paragraph")
        }
        let expressions = inline.compactMap { node -> String? in
            guard case let .math(latex, display: false, source: _) = node else { return nil }
            return latex
        }
        XCTAssertEqual(expressions, ["E=mc^2", "a+b"])
        XCTAssertTrue(String(MarkdownNativeText.attributed(inline).characters).contains("$5"),
                      "Escaped currency must not turn into a math expression")
        guard case let .mathBlock(first, _) = document.blocks[1].content else {
            return XCTFail("Expected same-line display math block: \(document.blocks[1].content)")
        }
        XCTAssertTrue(first.contains("\\frac"))
        guard case let .mathBlock(second, _) = document.blocks[2].content else {
            return XCTFail("Expected multiline display math block: \(document.blocks[2].content)")
        }
        XCTAssertTrue(second.contains("\\sum"))
        XCTAssertTrue(document.blocks.contains {
            if case let .code(code, _, _) = $0.content { code.contains("$must_not_render$") }
            else { false }
        })
    }

    func testDisplayMathInterruptsMixedProseAndPreservesSourceAndDiagrams() async throws {
        let tex = #"\sigma(t)=\frac{F(t)}{A},\qquad \int_0^T \sigma(t)\,dt"#
        for newline in ["\n", "\r\n", "\r"] {
            let source = ["---", "title: 试验🧪", "---", "混排 e\u{301} 👩🏽‍🔬：![小图](figure.svg) 与 $x$。",
                          "$$", tex, "$$", "$$", "a_{i}", "+b_j", "$$", "之后 [去](after.md)。",
                          "~~~mermaid", "flowchart TD", "A[曲线核对] --> B{有效数据}", "~~~",
                          "~~~mermaid", "not a valid diagram", "~~~"].joined(separator: newline)
            let document = try await MarkdownDocument.parse(source)
            let blocks = document.blocks
            XCTAssertEqual(blocks.count, 7)
            guard blocks.count == 7, case .html(let metadata) = blocks[0].content,
                  case .table = metadata.first,
                  case .paragraph(let before) = blocks[1].content,
                  case .mathBlock(let a, let aRange?) = blocks[2].content,
                  case .mathBlock(let b, let bRange?) = blocks[3].content,
                  case .paragraph(let after) = blocks[4].content,
                  case .mermaid(let yes, let yesLine, _) = blocks[5].content,
                  case .mermaid(let no, let noLine, _) = blocks[6].content else {
                XCTFail("Expected separate prose, display math, prose and diagrams: \(blocks.map(\.content))")
                continue
            }
            XCTAssertTrue(before.contains { if case .math("x", false, _) = $0 { true } else { false } })
            XCTAssertTrue(before.contains { if case .image("figure.svg", _, _) = $0 { true } else { false } })
            XCTAssertEqual(nativeLinks(after).map(\.0), ["after.md"])
            XCTAssertEqual(a, tex)
            let image = ImageRenderer(content: MarkdownFormulaView(latex: a, display: true, source: aRange).fixedSize())
            let pixels = try XCTUnwrap(image.cgImage, "The scientific formula must produce a native Canvas")
            XCTAssertGreaterThan(pixels.height, 22)
            XCTAssertEqual(b, "a_{i}\n+b_j")
            for (index, span, lines) in [(2, aRange, ["$$", tex, "$$"]), (3, bRange, ["$$", "a_{i}", "+b_j", "$$"])] {
                XCTAssertEqual(span, (source as NSString).range(of: lines.joined(separator: newline)))
                XCTAssertEqual(blocks[index].sourceRange, span)
                XCTAssertEqual(document.sourceIndex.block(containing: span), index)
            }
            XCTAssertEqual(yesLine, 13)
            XCTAssertEqual(noLine, 17)
            let theme = MarkdownMermaid.theme(dark: false)
            let valid = await MarkdownMermaid.image(yes, theme: theme)
            let invalid = await MarkdownMermaid.image(no, theme: theme)
            XCTAssertGreaterThan(try XCTUnwrap(valid).size.width, 0)
            XCTAssertNil(invalid)
        }
    }

    func testDisplayFenceRespectsIndentedCodeAndRevealsLaterValidBlocks() async throws {
        let invalid = "Before\n    $$\n    fake\n    $$\nAfter"
        let source = invalid + "\n\nNext\n$$\nx^2\n$$\n\n> quoted\n> $$\nplain\n$$\n\n# End"
        let document = try await MarkdownDocument.parse(source)
        let display = document.blocks.compactMap { block -> String? in
            guard case .mathBlock(let latex, _) = block.content else { return nil }
            return latex
        }
        XCTAssertEqual(display, ["x^2"])
        let text = document.blocks.compactMap { block -> String? in
            guard case .paragraph(let inline) = block.content else { return nil }
            return String(MarkdownNativeText.attributed(inline).characters)
        }.joined(separator: "\n")
        XCTAssertTrue(text.contains("$$"))
        XCTAssertFalse(text.contains("~~~"), "Never leak parser-only fence markers: \(text)")
        XCTAssertNotNil(document.navigationIndex.anchorTarget("end"))
    }

    func testDisplayFenceDoesNotDefineFootnotesOrStealNeighboringReferences() async throws {
        let source = ["Before [^visible].", "$$", #"\text{www.example.org} + x[^inside]"#, "$$",
                      "After [link][dest] and [^visible].", "", "[dest]: target.md", "",
                      "[^visible]: A note.", "", "[^inside]: Must stay hidden."].joined(separator: "\n")
        let document = try await MarkdownDocument.parse(source)
        XCTAssertNotNil(document.navigationIndex.anchorTarget("fn-visible"))
        XCTAssertNil(document.navigationIndex.anchorTarget("fn-inside"))
        let raw = source as NSString
        let hit = document.navigationIndex.link(at: raw.range(of: "[link]").location + 1)
        XCTAssertEqual(hit?.action?.url?.relativeString, "target.md", "\(document.blocks)")
        let lastReference = raw.range(of: "[^visible].", options: .backwards)
        let reference = try XCTUnwrap(document.navigationIndex.link(at: lastReference.location + 2))
        XCTAssertEqual(reference.range, NSRange(location: lastReference.location, length: "[^visible]".utf16.count))
        XCTAssertNotNil(reference.action?.url?.fragment)
        let formulas = document.blocks.compactMap { block -> String? in
            if case .mathBlock(let latex, _) = block.content { latex } else { nil }
        }
        XCTAssertEqual(formulas, [#"\text{www.example.org} + x[^inside]"#])
    }


    func testDisplayEquationLabelOnlyRecognizesOneTrailingTopLevelLiteral() {
        for (source, body, label) in [
            (#"x^2\tag{7}"#, "x^2", "(7)"),
            (#"x+\text{note}\tag {S-2a.1}"#, #"x+\text{note}"#, "(S-2a.1)"),
            (#"\begin{cases}x,&x>0\\0,&x<0\end{cases}\tag{4}"#,
             #"\begin{cases}x,&x>0\\0,&x<0\end{cases}"#, "(4)"),
            ("x+1\n\\tag{2}\n", "x+1", "(2)"),
        ] {
            let extracted = MarkdownMath.displayLabel(in: source)
            XCTAssertEqual(extracted?.body, body, source)
            XCTAssertEqual(extracted?.label, label, source)
        }
        for source in [
            #"\tag{1}"#, #"x\tag{}"#, #"x\tag{ }"#, #"x\tag*{2}"#,
            #"x\tag{\text{2}}"#, #"x\tag{1}\tag{2}"#, #"x\tag{2}+y"#,
            #"x\text{\tag{2}}"#, #"\begin{aligned}x\tag{2}"#,
            #"x\\tag{2}"#, #"x % \tag{2}"#, #"x\tag{1"#,
            #"x\tag{"# + String(repeating: "x", count: 25) + "}",
        ] {
            XCTAssertNil(MarkdownMath.displayLabel(in: source), source)
        }
    }

    func testDollarFencesRespectMarkdownContainersAndLiteralBoundaries() async throws {
        let quote = "> 引用\n> $$\n> \\begin{aligned}\n> x &= y \\\\\n> z &= w\n> \\end{aligned}\n> $$\n> 结束"
        let list = "- 开始\n  $$\n  \\text{www.example.org} + x_1\n  $$\n  结束"
        let code = "~~~text\n$$\nnot math\n$$\n~~~"
        let literal = "行内代码 \u{60}one\n$$\ntwo\u{60}。\n\\$$\n未闭合\n$$\n\n# Next"
        let escaped = "\\$\\$\nEscaped dollars\n\\$\\$"
        let entities = "&#36;&#36;\nEntity dollars\n&#36;&#36;"
        let source = [quote, list, code, literal, escaped, entities].joined(separator: "\n\n")
        let document = try await MarkdownDocument.parse(source)
        let top = document.blocks.map(\.content)
        guard case .quote(let quoted) = top.first,
              case .list(_, _, let items) = top.dropFirst().first else { return XCTFail("Lost containers") }
        for (blocks, tex) in [(quoted, "\\begin{aligned}\nx &= y \\\\\nz &= w\n\\end{aligned}"),
                              (try XCTUnwrap(items.first).blocks, "\\text{www.example.org} + x_1")] {
            XCTAssertEqual(blocks.count, 3)
            guard blocks.count == 3, case .mathBlock(let latex, let range?) = blocks[1] else {
                XCTFail("Expected nested display math: \(blocks)")
                continue
            }
            XCTAssertEqual(latex, tex)
            XCTAssertTrue((source as NSString).substring(with: range).hasPrefix("$$\n"))
        }
        XCTAssertTrue(top.contains { if case .code("$$\nnot math\n$$\n", _, _) = $0 { true } else { false } })
        XCTAssertFalse(top.contains { if case .mathBlock = $0 { true } else { false } })
        for text in ["Escaped dollars", "Entity dollars"] {
            XCTAssertTrue(top.contains {
                guard case .paragraph(let inlines) = $0 else { return false }
                return String(MarkdownNativeText.attributed(inlines).characters) == "$$ \(text) $$"
            }, text)
        }
        XCTAssertNotNil(document.navigationIndex.anchorTarget("next"))
    }

    func testMathWithMarkdownDelimitersStillTypesetsWholeExpression() async throws {
        for formula in [
            "$x*y*z$",
            "$a_{i} + b_{j}$",
            "$\\frac{a_b}{\\sqrt{x}}$",
            "$\\mathbf{x}^T$",
        ] {
            let source = "Prose before " + formula + " and after."
            let document = try await MarkdownDocument.parse(source)
            guard case let .paragraph(inline) = document.blocks.first?.content else {
                return XCTFail("Missing paragraph for \(formula)")
            }
            let expressions = inline.compactMap { node -> String? in
                if case let .math(latex, display: false, source: _) = node { latex } else { nil }
            }
            XCTAssertEqual(expressions, [String(formula.dropFirst().dropLast())],
                           "Math extension must not let GFM emphasis split TeX: \(inline)")
        }
    }

    func testLiteralAndEntityMathMarkersDoNotDisableOrInventFormulas() async throws {
        let marker = "\u{E000}BAILEY_PROSE_0\u{E001}"
        for literal in [marker, "&#57344;BAILEY_PROSE_0&#57345;"] {
            let source = "前 👩‍🚀 " + literal + " and $x_i$ and $y^2$."
            let document = try await MarkdownDocument.parse(source)
            guard case .paragraph(let inline) = document.blocks.first?.content else {
                return XCTFail("Missing prose")
            }
            let expressions = inline.compactMap { node -> (String, NSRange?)? in
                guard case .math(let latex, false, let source) = node else { return nil }
                return (latex, source)
            }
            XCTAssertEqual(expressions.map(\.0), ["x_i", "y^2"])
            XCTAssertEqual(expressions.compactMap(\.1), ["$x_i$", "$y^2$"].map {
                (source as NSString).range(of: $0)
            })
            XCTAssertEqual(MarkdownSelectionText.copy(NSRange(location: 0, length: source.utf16.count),
                                                      from: document),
                           "前 👩‍🚀 " + marker + " and x_i and y^2.")
            XCTAssertEqual(MarkdownSelectionText.copy((source as NSString).range(of: literal), from: document),
                           marker)
        }
        let source = "[&#57344;BAILEY_PROSE_0&#57345;](guide.md) and $x$"
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(MarkdownSelectionText.copy(NSRange(location: 0, length: source.utf16.count),
                                                  from: document), marker + " and x")
    }

    func testMathTokenizationHonorsSourceEscapesAndDoesNotInventFormulae() async throws {
        let document = try await MarkdownDocument.parse("escaped \\$x\\$ and $y$")
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Missing escaped-dollar paragraph")
        }
        let expressions = inline.compactMap { node -> String? in
            if case let .math(latex, _, _) = node { latex } else { nil }
        }
        XCTAssertEqual(expressions, ["y"])
        XCTAssertTrue(String(MarkdownNativeText.attributed(inline).characters).contains("$x$"))
        for source in ["unclosed $x", "cost $5", "\\$escaped"] {
            let document = try await MarkdownDocument.parse(source)
            guard case let .paragraph(inline) = document.blocks.first?.content else {
                return XCTFail("Missing literal paragraph")
            }
            XCTAssertFalse(inline.contains { if case .math = $0 { true } else { false } },
                           "Unexpected formula from \(source)")
        }
    }

    func testCurrencyDollarsCannotConsumeLaterValidMathOpeners() async throws {
        for (source, expected) in [
            ("Cost $5 and equation $E=mc^2$ is inline.", ["E=mc^2"]),
            ("Costs $5 and $10 then $x_i$", ["x_i"]),
            ("Price $5 and \\$escaped, then $\\alpha + 1$", ["\\alpha + 1"]),
        ] {
            let document = try await MarkdownDocument.parse(source)
            guard case let .paragraph(inline) = document.blocks.first?.content else {
                return XCTFail("Missing prose for \(source)")
            }
            let expressions = inline.compactMap { node -> String? in
                guard case let .math(latex, display: false, source: _) = node else { return nil }
                return latex
            }
            XCTAssertEqual(expressions, expected,
                           "A rejected currency delimiter must not consume a later math opener: \(source)")
            XCTAssertTrue(MarkdownNativeText.attributed(inline).characters.contains("5"),
                          "Ordinary currency must remain readable")
        }
    }

    func testMathCannotSwallowInlineCodeOrLinksBetweenDelimiters() async throws {
        let source = "Open $alpha `literal` beta$ then $x$ and $open [docs](guide.md) close$ then $y$."
        let document = try await MarkdownDocument.parse(source)
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Expected Markdown prose")
        }
        let expressions = inline.compactMap { node -> String? in
            if case let .math(latex, display: false, source: _) = node { return latex }
            return nil
        }
        XCTAssertEqual(expressions, ["x", "y"],
                       "Math must not cross inline code or linked Markdown nodes")
        XCTAssertTrue(inline.contains {
            if case .code("literal", _) = $0 { return true }
            return false
        }, "Inline code must survive math tokenization")
        XCTAssertTrue(inline.contains {
            if case .link("guide.md", _, _) = $0 { return true }
            return false
        }, "Links inside a rejected formula candidate must remain interactive Markdown")
    }

    func testMathInGFMTableCellUsesNativeFormulaNode() async throws {
        let source = "| Name | Equation |\n| --- | --- |\n| x | $x_i*y_j$ |"
        let document = try await MarkdownDocument.parse(source)
        guard case let .table(_, rows, _) = document.blocks.first?.content else {
            return XCTFail("Expected GFM table")
        }
        XCTAssertEqual(rows.count, 1)
        guard let cell = rows.first?.last else { return XCTFail("Missing formula cell") }
        XCTAssertTrue(cell.contains {
            if case let .math(latex, _, _) = $0 { latex == "x_i*y_j" } else { false }
        }, "Math in GFM table must not be swallowed by inline emphasis: \(cell)")
    }

    func testMalformedMathRemainsVisibleInsteadOfVanishing() throws {
        for latex in ["\\unknowncommand", "\\frac{", "\\left(x"] {
            let window = NSWindow(
                contentRect: NSRect(x: -1800, y: -1800, width: 460, height: 140),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: MarkdownFormulaView(latex: latex, display: false))
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 1,
                                 "Malformed TeX must not collapse to invisible zero-width content: \(latex)")
            XCTAssertGreaterThan(host.fittingSize.height, 1,
                                 "Malformed TeX must retain readable native fallback height")
            window.close()
        }
    }

    func testMermaidSourceAndAllDependencyDiagramTypesRender() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourcePackages = ProcessInfo.processInfo.environment["BAILEY_SOURCE_PACKAGES"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appending(path: ".build/SourcePackages", directoryHint: .isDirectory)
        let directory = sourcePackages.appending(path: "checkouts/MermaidKit/Fixtures/diagrams")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "mmd" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertEqual(files.count, 30, "Verify every diagram type from the pinned dependency")
        var sources: [(name: String, code: String)] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let markdown = "```mermaid\n\(source)\n```"
            let document = try await MarkdownDocument.parse(markdown)
            guard case let .mermaid(code, _, _) = document.blocks.first?.content else {
                return XCTFail("Mermaid must remain a native AST block: \(file.lastPathComponent)")
            }
            XCTAssertEqual(code.trimmingCharacters(in: .whitespacesAndNewlines),
                           source.trimmingCharacters(in: .whitespacesAndNewlines))
            sources.append((file.lastPathComponent, code))
        }
        let savedLight = Theme.terminal(dark: false).name
        let savedDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: savedLight, dark: savedDark) }
        let clock = ContinuousClock()
        let start = clock.now
        var renderedCount = 0
        for dark in [false, true] {
            let themes = dark ? Theme.commonDarkThemes : Theme.commonLightThemes
            XCTAssertFalse(themes.isEmpty)
            for palette in themes {
                Theme.reloadSelection(light: dark ? savedLight : palette.name,
                                      dark: dark ? palette.name : savedDark)
                let theme = MarkdownMermaid.theme(dark: dark)
                XCTAssertEqual(theme.canvas, palette.backgroundNSColor)
                XCTAssertEqual(theme.ink, palette.foregroundNSColor)
                XCTAssertEqual(theme.accent, palette.accentNSColor)
                for (name, code) in sources {
                    let picture = await MarkdownMermaid.image(code, theme: theme)
                    try autoreleasepool {
                        let rendered = try XCTUnwrap(picture, "\(name), \(palette.name)")
                        let pixels = try XCTUnwrap(rendered.cgImage(forProposedRect: nil, context: nil, hints: nil))
                        XCTAssertGreaterThan(pixels.width, 0)
                        XCTAssertGreaterThan(pixels.height, 0)
                    }
                    renderedCount += 1
                }
            }
        }
        XCTAssertEqual(renderedCount, files.count * (Theme.commonLightThemes.count + Theme.commonDarkThemes.count))
        print("MERMAID_MATRIX renders=\(renderedCount) elapsed=\(start.duration(to: clock.now))")
    }

    func testMermaidUsesDependencyLimitsAndIgnoresInertDirectives() async throws {
        let source = "flowchart TD\nA[Start] --> B[Done]"
        let original = await MarkdownMermaid.image(source, theme: MarkdownMermaid.theme(dark: false))
        let base = try XCTUnwrap(original)
        let cases = [
            source + "\nclick A \"https://example.invalid\"",
            source + "\nclick A callback",
            source + "\n" + String(repeating: "%% harmless comment\n", count: 200),
            source + "\n%% " + String(repeating: "a", count: 20_000),
        ]
        for code in cases {
            let result = await MarkdownMermaid.image(code, theme: MarkdownMermaid.theme(dark: false))
            XCTAssertEqual(try XCTUnwrap(result).size, base.size)
        }
        let oversized = await MarkdownMermaid.image(source + "\n%% " + String(repeating: "a", count: 50_001), theme: MarkdownMermaid.theme(dark: false))
        XCTAssertNil(oversized)
        let invalid = await MarkdownMermaid.image("not a diagram", theme: MarkdownMermaid.theme(dark: false))
        XCTAssertNil(invalid)
        let theme = MarkdownMermaid.theme(dark: false)
        let cancelled = Task { await MarkdownMermaid.image(source, theme: theme) }
        cancelled.cancel()
        let cancelledImage = await cancelled.value
        XCTAssertNil(cancelledImage)
    }

    func testMarkdownFailureMessagesUseTheEditorLanguageAndOriginalLine() throws {
        for (language, diagram, markdown) in [
            ("zh-Hans", "无法渲染第 85 行的 Mermaid 图表。", "无法渲染 Markdown。"),
            ("en", "Could not render Mermaid at line 85.", "Could not render Markdown.")
        ] {
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            let key = "Could not render Mermaid at line %lld."
            let template = bundle.localizedString(forKey: key, value: nil, table: "Editor")
            XCTAssertEqual(String(format: template, 85 as Int64), diagram)
            XCTAssertEqual(bundle.localizedString(forKey: "Could not render Markdown.", value: nil, table: "Editor"), markdown)
        }
    }

    func testMermaidDiagnosticUsesOriginalLineAndMathFence() async throws {
        let source = "\u{FEFF}---\r\ntitle: 中文\r\n---\r\n\r\nA note[^ref].\r\n\r\n[^ref]: Definition.\r\n\r\n```mermaid\r\ninvalid\r\n```\r\n\r\n> ```mermaid\r\n> invalid\r\n> ```\r\n\r\n```math\r\nx^2+y^2\r\n```"
        let doc = try await MarkdownDocument.parse(source)
        let mermaid = try XCTUnwrap(doc.blocks.first { if case .mermaid = $0.content { return true }; return false })
        guard case let .mermaid(_, line, _) = mermaid.content else { return XCTFail("Missing Mermaid block") }
        XCTAssertEqual(line, 9)
        XCTAssertEqual(mermaid.line, line)
        let quote = try XCTUnwrap(doc.blocks.first { if case .quote = $0.content { return true }; return false })
        guard case .quote(let children) = quote.content,
              case .mermaid(_, let nestedLine, _) = children.first else { return XCTFail("Missing nested Mermaid") }
        XCTAssertEqual(nestedLine, 13)
        guard case .mathBlock(let latex, _) = doc.blocks.first(where: {
            if case .mathBlock = $0.content { return true }; return false
        })?.content else { return XCTFail("GitHub math fence must use the existing formula renderer") }
        XCTAssertEqual(latex.trimmingCharacters(in: .whitespacesAndNewlines), "x^2+y^2")
    }

    func testFencedCodeLanguageAndLiteralUnsafeText() async throws {
        let fence4 = String(repeating: "\u{60}", count: 4)
        let fence3 = String(repeating: "\u{60}", count: 3)
        let source = [
            fence4 + "swift", "let literal = " + String(reflecting: fence3),
            "<script>must not run</script>", fence4, "",
            fence3 + "mermaid", "flowchart TD", "  Start --> Done", fence3,
        ].joined(separator: "\n")
        let doc = try await MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 2)
        guard case let .code(code, language, _) = doc.blocks[0].content else {
            return XCTFail("Missing code fence")
        }
        XCTAssertEqual(language, "swift")
        XCTAssertTrue(code.contains("let literal"))
        XCTAssertTrue(code.contains("<script>must not run</script>"))
        guard case let .mermaid(source, line, _) = doc.blocks[1].content else {
            return XCTFail("Missing Mermaid source node")
        }
        XCTAssertTrue(source.contains("Start --> Done"))
        XCTAssertGreaterThan(line, 1)
    }

    func testFrontMatterWithBOMAndInvalidHeaderIsNondestructive() async throws {
        let source = "\u{FEFF}---\r\nname: Example\r\ndescription: |\r\n  First line\r\n  Second line\r\n---\r\n# Body\r\n"
        let document = try await MarkdownDocument.parse(source)
        XCTAssertNil(document.warning)
        guard case .html(let nodes) = document.blocks.first?.content,
              case .table(_, let rows) = nodes.first else {
            return XCTFail("Front matter must display above the body as a key/value table")
        }
        XCTAssertEqual(MarkdownSelectionText.plainHTMLText(rows[0].cells[0].nodes), "name")
        XCTAssertEqual(MarkdownSelectionText.plainHTMLText(rows[0].cells[1].nodes), "Example")
        XCTAssertTrue(MarkdownSelectionText.plainHTMLText(rows[1].cells[1].nodes).contains("First line"))
        guard case .heading = document.blocks.dropFirst().first?.content else {
            return XCTFail("Original body must follow the table")
        }
        XCTAssertEqual(document.blocks[1].line, 7)

        let unclosed = try await MarkdownDocument.parse("---\nname: broken\nNo ending marker")
        XCTAssertNotNil(unclosed.warning)
        XCTAssertTrue(unclosed.blocks.count > 0)

        let nonLeading = try await MarkdownDocument.parse("# Heading\n\n---\nname: value\n---")
        guard case .heading = nonLeading.blocks.first?.content else {
            return XCTFail("A non-leading thematic break must not become front matter")
        }

        let oversized = "---\nname: " + String(repeating: "b", count: 65536) + "\n---\n# Body"
        let oversizedDocument = try await MarkdownDocument.parse(oversized)
        XCTAssertNotNil(oversizedDocument.warning)
    }

    func testFrontMatterPreservesNestedValuesAndOriginalUnicodeCoordinates() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = ["\u{FEFF}---", "title: '中文 🧪'", "enabled: false", "count: 0", "none: null",
                          "emptyList: []", "emptyMap: {}", "nested:", "  values:", "    - first",
                          "    - \"second\\nline\"", "firstValue: one", "secondValue: two", "---", "# Body"].joined(separator: ending)
            let document = try await MarkdownDocument.parse(source)
            XCTAssertNil(document.warning)
            guard case .html(let nodes) = document.blocks.first?.content,
                  case .table(_, let rows) = nodes.first else { return XCTFail("Missing metadata table") }
            XCTAssertEqual(rows.count, 9)
            let text = MarkdownSelectionText.plainHTMLText(nodes)
            for value in ["中文 🧪", "false", "0", "null", "[]", "{}", "first", "second\nline", "one", "two"] {
                XCTAssertTrue(text.contains(value), value)
            }
            guard case .table(_, let nestedRows) = rows[6].cells[1].nodes.first,
                  case .list(_, _, let items) = nestedRows[0].cells[1].nodes.first else {
                return XCTFail("Nested maps and sequences must remain native structures")
            }
            XCTAssertEqual(items.count, 2)
            let all = try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document))
            let copied = MarkdownSelectionText.copy(all, from: document)
            XCTAssertTrue(copied.hasPrefix("title\t中文 🧪\nenabled\tfalse\ncount\t0\nnone\tnull\n"), copied)
            XCTAssertTrue(copied.contains("nested\tvalues\t- first\n- second\nline\nfirstValue\tone\nsecondValue\ttwo"), copied)
            XCTAssertTrue(copied.contains("Body"))
            XCTAssertFalse(copied.contains("---"))
            let matches = await MarkdownSelectionText.find("second\nline", in: document)
            let results = try XCTUnwrap(matches)
            XCTAssertEqual(results.count, 1)
            let expected = (source as NSString).range(of: "\"second\\nline\"")
            XCTAssertEqual(results.location(at: 0)?.sourceOffset, expected.location)
            XCTAssertEqual(document.sourceIndex.block(atUTF16Offset: expected.location), 0)
            let body = try XCTUnwrap(document.blocks.first { $0.anchor == "body" })
            XCTAssertEqual(body.sourceRange, (source as NSString).range(of: "# Body"))
        }
        for header in ["", "{}"] {
            let document = try await MarkdownDocument.parse("---\n\(header)\n---\n# Body")
            guard case .heading = document.blocks.first?.content else { return XCTFail("Empty metadata needs no table") }
        }
        let ambiguous = try await MarkdownDocument.parse("---\n# A real Markdown heading\n---\n# Body")
        XCTAssertNil(ambiguous.warning)
        XCTAssertTrue(ambiguous.headingOutline.contains { $0.title == "A real Markdown heading" })
        let deepSource = "---\nkey: " + String(repeating: "[", count: 40) + "visible value"
            + String(repeating: "]", count: 40) + "\n---\n# Body"
        let deep = try await MarkdownDocument.parse(deepSource)
        XCTAssertEqual(deep.warning, "Front matter is too complex to preview.")
        let deepText = MarkdownSelectionText.copy(try XCTUnwrap(MarkdownSelectionText.fullSelection(in: deep)), from: deep)
        XCTAssertTrue(deepText.contains("visible value"))
        XCTAssertTrue(deepText.contains("Body"))

        let entries = Array(repeating: "item", count: 120).joined(separator: ", ")
        let aliases = (0..<80).map { "copy\($0): *list" }.joined(separator: "\n")
        let expandedSource = "---\nshared: &list [\(entries)]\n\(aliases)\n---\n# Body"
        XCTAssertLessThan(expandedSource.utf8.count, 2_000)
        let expanded = try await MarkdownDocument.parse(expandedSource)
        XCTAssertEqual(expanded.warning, "Front matter is too complex to preview.")
        let expandedText = MarkdownSelectionText.copy(
            try XCTUnwrap(MarkdownSelectionText.fullSelection(in: expanded)), from: expanded
        )
        for original in ["shared:", "copy79:", "Body"] {
            XCTAssertTrue(expandedText.contains(original), original)
        }

        let emptyValue = try await MarkdownDocument.parse("---\n? empty\nnext: value\n---\n# Body")
        guard case .html(let emptyNodes) = emptyValue.blocks.first?.content else {
            return XCTFail("Implicit empty values must not be mistaken for YAML aliases")
        }
        let emptyText = MarkdownSelectionText.copy(try XCTUnwrap(MarkdownSelectionText.fullSelection(in: emptyValue)), from: emptyValue)
        XCTAssertEqual(MarkdownSelectionText.plainHTMLText(emptyNodes), "empty\t\nnext\tvalue")
        XCTAssertTrue(emptyText.hasPrefix("empty\t\nnext\tvalue"), emptyText)
        let duplicate = try await MarkdownDocument.parse("---\nkey: one\nkey: two\n---\n# Body")
        XCTAssertNotNil(duplicate.warning)
        let duplicateText = MarkdownSelectionText.copy(try XCTUnwrap(MarkdownSelectionText.fullSelection(in: duplicate)), from: duplicate)
        XCTAssertTrue(duplicateText.contains("one"))
        XCTAssertTrue(duplicateText.contains("two"))
        for value in ["one", "[one, two]", "{nested: value}", "[]", "{}"] {
            let yaml = "default: &value \(value)\ncopy: *value\n"
            let source = "---\n" + yaml + "---\n# Body"
            let aliased = try await MarkdownDocument.parse(source)
            guard case .rawHTML(let visible, let range) = aliased.blocks.first?.content else {
                return XCTFail("An alias cannot use its definition's source coordinates")
            }
            XCTAssertEqual(visible, yaml)
            XCTAssertEqual(range, (source as NSString).range(of: yaml))
            let copied = MarkdownSelectionText.copy(try XCTUnwrap(MarkdownSelectionText.fullSelection(in: aliased)), from: aliased)
            XCTAssertTrue(copied.contains("*value"), "Alias source stays visible instead of claiming the anchor's coordinates")
            XCTAssertTrue(copied.contains("Body"))
        }
        let literal = try await MarkdownDocument.parse("---\ntext: '*literal'\n---\n# Body")
        guard case .html(let literalNodes) = literal.blocks.first?.content else {
            return XCTFail("An asterisk in quoted text is not an alias")
        }
        XCTAssertEqual(MarkdownSelectionText.plainHTMLText(literalNodes), "text\t*literal")
        let flowSource = "---\nflow: {emoji: 🧪, later: \"quoted\\nvalue\"}\n---\n# Body"
        let flow = try await MarkdownDocument.parse(flowSource)
        let matches = await MarkdownSelectionText.find("quoted\nvalue", in: flow)
        XCTAssertEqual(matches?.count, 1)
        XCTAssertEqual(matches?.location(at: 0)?.sourceOffset,
                       (flowSource as NSString).range(of: "\"quoted\\nvalue\"").location)
    }

    func testMarkdownFormatsAndHTMLNeverExecute() async throws {
        for extensionName in ["md", "markdown", "mdx", "MDX"] {
            XCTAssertTrue(MarkdownDocument.supports("/repo/README.\(extensionName)"))
        }
        XCTAssertFalse(MarkdownDocument.supports("/repo/main.swift"))

        let source = """
        Before <strong>bold</strong> after.

        <div><p>Inner <em>emphasis</em></p>
        <script>alert("danger")</script></div>

        import Chart from "./Chart"

        <Chart data={values} />
        {score + 1}
        """
        let document = try await MarkdownDocument.parse(source)
        XCTAssertTrue(document.blocks.contains {
            if case .html = $0.content { return true }
            return false
        })
        // Neither the parser nor renderer may turn MDX into executable components.
        let renderText = document.blocks.map(describe).joined(separator: "\n")
        XCTAssertTrue(renderText.contains("Chart"), renderText)
        XCTAssertTrue(renderText.contains("score + 1"), renderText)
    }

    func testInlineHTMLDetailsOpenStateSurvivesNativeASTProjection() async throws {
        let source = """
            # HTML inline

            <span>Alpha </span><strong>Beta</strong><span> Gamma</span>

            <details open><summary><strong>Notes</strong></summary><span>One </span><em>Two</em> Three</details>
            """
        for _ in 0..<10 {
            let document = try await MarkdownDocument.parse(source)
            let nativeHTML = document.blocks.flatMap { block -> [MarkdownHTML] in
                if case let .html(nodes) = block.content { return nodes }
                return []
            }
            let details = nativeHTML.compactMap { node -> ([MarkdownHTML], [MarkdownHTML], Bool)? in
                guard case let .details(label, children, open, _) = node else { return nil }
                return (label, children, open)
            }
            XCTAssertEqual(details.count, 1)
            let detail = try XCTUnwrap(details.first)
            XCTAssertEqual(MarkdownSelectionText.plainHTMLText(detail.0), "Notes")
            XCTAssertTrue(detail.0.contains { if case .format(_, .bold) = $0 { return true }; return false })
            XCTAssertTrue(detail.2, "The native HTML AST must preserve the open attribute")
            XCTAssertTrue(detail.1.contains {
                if case .format(_, .italic) = $0 { return true }
                return false
            }, "Inline emphasis nested inside details must remain in the native AST")
        }
    }

    func testSameLineHTMLContainersBecomeNativeBlocks() async throws {
        let cases = [
            "<details><summary>Notes</summary><p>Editable content</p></details>",
            "<p><img src=\"badge.svg\" alt=\"Small badge\" width=\"48\" height=\"32\"></p>",
            "<img src=\"badge.svg\" alt=\"Responsive badge\">",
            "<picture><source media=\"(prefers-color-scheme: dark)\" srcset=\"dark.svg\"><img src=\"light.svg\" alt=\"Theme badge\"></picture>",
        ]
        for html in cases {
            let document = try await MarkdownDocument.parse("# Heading\n\n" + html + "\n")
            guard document.blocks.count == 2 else {
                return XCTFail("Unexpected block count: \(document.blocks.count)")
            }
            guard case let .html(nodes) = document.blocks[1].content else {
                return XCTFail("Expected native HTML for \(html), got \(document.blocks[1].content)")
            }
            XCTAssertFalse(nodes.isEmpty)
            if html.hasPrefix("<details>") {
                XCTAssertTrue(nodes.contains {
                    if case .details = $0 { return true }; return false
                }, "A closed HTML details must become a native control: \(nodes)")
            } else {
                XCTAssertTrue(nodes.contains { node in
                    if case .image = node { return true }
                    if case .paragraph(let children) = node {
                        return children.contains { if case .image = $0 { return true }; return false }
                    }
                    return false
                }, "HTML image must reach native image view: \(nodes)")
            }
        }
    }

    func testHTMLTableSpansRespectRowGroupsAndKeepNestedTablesSeparate() throws {
        let source = """
            <table><caption>Experiment</caption>
            <thead><tr><th colspan="2" align="right">Group</th><th>Score</th></tr></thead>
            <tbody><tr><th rowspan="0">Material</th><td>First</td><td>10</td></tr>
            <tr><td colspan="2">Second</td></tr></tbody>
            <tbody><tr><td rowspan="999999999999999999999">Third</td>
            <td><table><tr><td>Nested</td></tr></table></td></tr></tbody>
            <tfoot><tr><td colspan="999999999999999999999">Total</td></tr></tfoot>
            </table>
            """
        let projection = try XCTUnwrap(MarkdownHTML.parse(source))
        guard case .table(let caption, let rows)? = projection.nodes.first else {
            return XCTFail("Missing table")
        }
        XCTAssertEqual(MarkdownSelectionText.plainHTMLText(caption), "Experiment")
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows.map { $0.cells.map(\.columns) },
                       [[0..<2, 2..<3], [0..<1, 1..<2, 2..<3], [1..<3], [0..<1, 1..<2], [0..<1000]])
        XCTAssertEqual(rows[1].cells[0].rowSpan, 2)
        XCTAssertEqual(rows[3].cells[0].rowSpan, 1)
        XCTAssertEqual(rows[0].cells[0].alignment, .trailing)
        XCTAssertEqual(rows[0].cells[1].alignment, .center)
        XCTAssertEqual(rows[1].cells[1].alignment, .leading)
        XCTAssertEqual(rows.map(\.shaded), [false, false, true, false, false])
        guard case .table(_, let nested)? = rows[3].cells[1].nodes.first else {
            return XCTFail("Missing nested table")
        }
        XCTAssertEqual(nested.count, 1)
        XCTAssertEqual(MarkdownSelectionText.plainHTMLText(nested[0].cells[0].nodes), "Nested")

        let invalid = try XCTUnwrap(MarkdownHTML.parse("""
            <table><tr><td colspan="0" rowspan="-1">A</td><td colspan=" +2junk">B</td></tr></table>
            """))
        guard case .table(_, let invalidRows)? = invalid.nodes.first else { return XCTFail("Missing implicit body") }
        XCTAssertEqual(invalidRows[0].cells.map(\.columns), [0..<1, 1..<3])
        XCTAssertEqual(invalidRows[0].cells.map(\.rowSpan), [1, 1])
    }

    func testHTMLPictureSourceOrderAndFallbackKeepOriginalTokens() async throws {
        let source = """
            <picture>
              <source media="(min-width: 1000px)" srcset="unsupported.svg">
              <source media="(prefers-color-scheme: dark)" srcset="first.svg">
              <source media="(prefers-color-scheme: dark)" srcset="second.svg">
              <img src="fallback.svg" alt="Badge" width="48">
            </picture>
            """
        let document = try await MarkdownDocument.parse(source)
        guard case .html(let nodes) = document.blocks.first?.content,
              case .image(let image) = nodes.first else {
            return XCTFail("Expected a native picture")
        }
        XCTAssertEqual(image.url(dark: true)?.relativeString, "first.svg")
        XCTAssertEqual(image.url(dark: false)?.relativeString, "fallback.svg")
        XCTAssertEqual(image.alt, "Badge")
        XCTAssertEqual(image.width, 48)
        XCTAssertEqual(image.candidates.count, 2)
        let original = source as NSString
        XCTAssertEqual(original.substring(with: try XCTUnwrap(image.candidates.first?.source)),
                       "<source media=\"(prefers-color-scheme: dark)\" srcset=\"first.svg\">")
        XCTAssertEqual(original.substring(with: try XCTUnwrap(image.source)),
                       "<img src=\"fallback.svg\" alt=\"Badge\" width=\"48\">")
    }

    func testStandaloneInlineAudioUsesNativeMediaInsteadOfRawHTML() async throws {
        let source = "# Audio\n\n<audio controls src=\"sound.wav\" autoplay loop></audio>\n"
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.blocks.count, 2)
        guard case let .html(nodes) = document.blocks[1].content,
              case let .media(candidates, video, _) = nodes.first else {
            return XCTFail("Expected native audio from inline HTML, got \(document.blocks[1].content)")
        }
        XCTAssertFalse(video)
        XCTAssertEqual(candidates.map(\.relativeString), ["sound.wav"])
    }

    func testMediaDeclarationDoesNotRejectPlayableCandidatesByExtension() async throws {
        for source in [
            "<video controls src=\"sound.m4a\"></video>",
            "<audio controls><source src=\"clip.mp4\"></audio>",
            "<audio controls><source src=\"unknown.bin\"></audio>",
        ] {
            let document = try await MarkdownDocument.parse(source)
            guard case .html(let nodes)? = document.blocks.first?.content,
                  case .media? = nodes.first else {
                XCTFail("Media must be projected before attempting native decoding: \(source)")
                continue
            }
        }
    }

    func testMediaFallbackUsesActualDecodedKindAndReleasesStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "TestFixtures/Media/demo-audio.m4a")
        let original = try Data(contentsOf: fixture)
        try Data("not a media container".utf8).write(to: root.appending(path: "invalid.mp4"))
        try original.write(to: root.appending(path: "audio.mp4"))
        let resource = PreviewResource(path: root.appending(path: "README.md").path,
                                       directory: root.path, backend: LocalWorkspaceBackend.shared)
        let source = """
            <video controls src="invalid.mp4">
              <source src="missing.mp4">
              <source src="audio.mp4">
              <source src="unused.mov">
            </video>
            """
        let document = try await MarkdownDocument.parse(source)
        guard case .html(let nodes)? = document.blocks.first?.content,
              case .media(let candidates, let video, _)? = nodes.first else {
            return XCTFail("Missing ordered native media candidates")
        }
        XCTAssertTrue(video)
        XCTAssertEqual(candidates.map(\.relativeString), ["invalid.mp4", "missing.mp4", "audio.mp4", "unused.mov"])
        let directory: URL
        do {
            let accepted = try await MarkdownMedia.load(candidates, from: resource)
            XCTAssertEqual(accepted.url.relativeString, "audio.mp4")
            XCTAssertEqual(accepted.media.kind, .audio)
            XCTAssertEqual(try Data(contentsOf: accepted.stagedFile), original)
            directory = accepted.stagedFile.deletingLastPathComponent()
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testInlineSVGPreservesLiteralXMLAndCompleteSourceRange() async throws {
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="80" height="24" viewBox="0 0 80 24"><title>图 *A* &amp; B</title><rect width="80" height="24" fill="white"/><text x="2" y="16" fill="black">a_b * x &lt; y</text></svg>"#
        // A line beginning with <title> starts a CommonMark HTML block.
        // Keep the inline island inside a real paragraph across physical lines.
        let multiline = svg.replacingOccurrences(of: "x &lt;", with: "x\n&lt;")
        let nestedMultiline = svg.replacingOccurrences(of: "*A*", with: "*A\nB*")
        for xml in [svg, multiline, nestedMultiline] {
            for ending in ["\n", "\r\n", "\r"] {
                for (prefix, continuation) in [("", ""), ("> ", "> "), ("- ", "  ")] {
                    let lines = ("前 **before** " + xml + " **after** 后").components(separatedBy: "\n")
                    let source = lines.enumerated().map {
                        ($0.offset == 0 ? prefix : continuation) + $0.element
                    }.joined(separator: ending)
                    let document = try await MarkdownDocument.parse(source)
                    let content = try XCTUnwrap(document.blocks.first?.content)
                    let paragraph: MarkdownNativeBlock
                    switch content {
                    case .quote(let children): paragraph = try XCTUnwrap(children.first)
                    case .list(_, _, let items): paragraph = try XCTUnwrap(items.first?.blocks.first)
                    default: paragraph = content
                    }
                    guard case .paragraph(let inline) = paragraph else {
                        XCTFail("Expected native mixed paragraph: \(source)"); continue
                    }
                    let nodes = inline.flatMap { value -> [MarkdownHTML] in
                        if case .html(let html) = value { return html }
                        return []
                    }
                    guard case .svg(let literal, let alt, let range)? = nodes.first else {
                        XCTFail("Expected native inline SVG: \(inline)"); continue
                    }
                    XCTAssertEqual(literal, xml, source)
                    XCTAssertEqual(alt, xml == nestedMultiline ? "图 *A\nB* & B" : "图 *A* & B", source)
                    let original = source as NSString
                    let begin = original.range(of: "<svg").location
                    let end = NSMaxRange(original.range(of: "</svg>"))
                    XCTAssertEqual(range, NSRange(location: begin, length: end - begin), source)
                    let image = try SVGArtwork.render(Data(literal.utf8))
                    XCTAssertEqual(image.pointSize, CGSize(width: 80, height: 24))
                    let expected = try SVGArtwork.render(Data(xml.utf8))
                    XCTAssertEqual(image.image.dataProvider?.data as Data?, expected.image.dataProvider?.data as Data?, source)
                }
            }
        }
    }

    func testBlockSVGAndProtectedProseShareOriginalXMLAndSourceRanges() async throws {
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
            <title>原始 *title* &amp; 中文</title>
            <rect width="40" height="20" fill="red"/>
            </svg>
            """
        for ending in ["\n", "\r\n", "\r"] {
            for (prefix, continuation) in [("", ""), ("> ", "> "), ("- ", "  ")] {
                let source = svg.components(separatedBy: "\n").enumerated().map {
                    ($0.offset == 0 ? prefix : continuation) + $0.element
                }.joined(separator: ending)
                let document = try await MarkdownDocument.parse(source)
                let content = try XCTUnwrap(document.blocks.first?.content)
                let block: MarkdownNativeBlock
                switch content {
                case .quote(let children): block = try XCTUnwrap(children.first)
                case .list(_, _, let items): block = try XCTUnwrap(items.first?.blocks.first)
                default: block = content
                }
                guard case .html(let nodes) = block, case .svg(let xml, let alt, let range)? = nodes.first else {
                    XCTFail("Expected block SVG: \(block)"); continue
                }
                XCTAssertEqual(xml, svg, source)
                XCTAssertEqual(alt, "原始 *title* & 中文", source)
                let raw = source as NSString
                let begin = raw.range(of: "<svg").location
                XCTAssertEqual(range, NSRange(location: begin, length: raw.length - begin), source)
                XCTAssertEqual(try SVGArtwork.render(Data(xml.utf8)).pointSize, CGSize(width: 40, height: 20))
            }
        }
        let inline = svg.replacingOccurrences(of: "\n", with: "")
        let source = "---\ntitle: Test\n---\n\nBefore $x^2$ " + inline + " after[^note].\n\n[^note]: 中文"
        let document = try await MarkdownDocument.parse(source)
        let location = (source as NSString).range(of: "Before $x^2$").location
        let body = try XCTUnwrap(document.sourceIndex.block(atUTF16Offset: location))
        guard case .paragraph(let inlines) = document.blocks[body].content else {
            return XCTFail("Expected original paragraph")
        }
        let nodes = inlines.flatMap { value -> [MarkdownHTML] in
            if case .html(let html) = value { return html }
            return []
        }
        guard case .svg(let xml, let alt, let range)? = nodes.first else {
            return XCTFail("Expected SVG after prose rewrite")
        }
        XCTAssertEqual(xml, inline)
        XCTAssertEqual(alt, "原始 *title* & 中文")
        XCTAssertEqual(range, (source as NSString).range(of: inline))
    }

    func testHTMLAndSVGStayNativeWithoutExecutingScripts() async throws {
        let html = MarkdownHTML.parse("""
            <p><img src="logo.svg" alt="Logo" width="40" height="24"></p>
            <details open><summary>Details</summary><strong>Safe</strong></details>
            <script>fetch("https://example.invalid")</script>
            """)
        XCTAssertNotNil(html)
        XCTAssertTrue(containsImageOrDetails(try XCTUnwrap(html).nodes))

        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="20" height="10">
          <rect width="20" height="10" fill="#f00" onclick="alert(1)" />
          <script>alert(1)</script>
        </svg>
        """
        let image = try SVGArtwork.render(Data(svg.utf8))
        XCTAssertEqual(image.image.width, 40)
        XCTAssertEqual(image.image.height, 20)
        XCTAssertThrowsError(try SVGArtwork.render(Data("<!DOCTYPE svg><svg/>".utf8)))
    }

    func testSVGOnlyAllowsLocalFragmentURLsInsideStyledGradientsAndFilters() throws {
        let source = """
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="12">
              <defs>
                <linearGradient id="safe"><stop offset="0" stop-color="red"/>
                  <stop offset="1" stop-color="blue"/></linearGradient>
                <filter id="localBlur"><feGaussianBlur stdDeviation="0.2"/></filter>
              </defs>
              <rect width="24" height="12" style="fill:url(#safe);filter:url(#localBlur)" onclick="alert(1)"/>
              <rect width="24" height="12" fill="url(#safe) url(https://example.invalid/exfil)"/>
              <rect width="24" height="12"
                style="fill:url(#safe);filter:url('https://example.invalid/exfil')"/>
              <rect width="24" height="12" fill="url('https://example.invalid/exfil')"/>
              <image href="file:///etc/passwd"/>
              <script>alert(1)</script>
            </svg>
            """
        let sanitized = try SVGArtwork.sanitizedXML(Data(source.utf8))
        let cleaned = sanitized.xml
        XCTAssertEqual(sanitized.omitted, ["@fill", "@href", "@onclick", "@style", "image", "script"])
        XCTAssertTrue(cleaned.contains("linearGradient"))
        XCTAssertTrue(cleaned.contains("fill:url(#safe)"),
                      "A valid local CSS gradient must survive sanitization")
        XCTAssertTrue(cleaned.contains("filter:url(#localBlur)"),
                      "A valid local SVG filter must survive sanitization")
        XCTAssertFalse(cleaned.contains("example.invalid"),
                       "Every URL function must be checked, not only the first one")
        XCTAssertFalse(cleaned.contains("file:///"))
        XCTAssertFalse(cleaned.contains("onclick"))
        XCTAssertFalse(cleaned.contains("<script"))
        let image = try SVGArtwork.render(Data(source.utf8))
        XCTAssertEqual(image.image.width, 48)
        XCTAssertEqual(image.image.height, 24)
        XCTAssertEqual(image.pointSize.width, 24)
        XCTAssertEqual(image.pointSize.height, 12)

        let gradient = """
            <svg xmlns="http://www.w3.org/2000/svg" width="40" height="12">
              <defs><linearGradient id="fade"><stop offset="0" stop-color="red"/>
                <stop offset="1" stop-color="blue"/></linearGradient></defs>
              <rect width="40" height="12" fill="url(#fade)"/>
            </svg>
            """
        let raster = NSBitmapImageRep(cgImage: try SVGArtwork.render(Data(gradient.utf8)).image)
        let left = try XCTUnwrap(raster.colorAt(x: 6, y: 12)?.usingColorSpace(.deviceRGB))
        let right = try XCTUnwrap(raster.colorAt(x: 74, y: 12)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(left.redComponent, right.redComponent + 0.25,
                             "SVG gradients must produce different actual pixel colors")
        XCTAssertGreaterThan(right.blueComponent, left.blueComponent + 0.25)
    }

    func testSVGReportsOmittedFeaturesAndKeepsClippingWithNegativeViewBox() throws {
        let text = """
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="16" viewBox="-12 -8 24 16">
              <defs>
                <clipPath id="left"><rect x="-12" y="-8" width="12" height="16"/></clipPath>
                <pattern id="p" width="1" height="1"><circle r="1"/></pattern>
                <foreignObject width="1" height="1"/>
                <symbol id="other" viewBox="0 0 6 8"><rect width="6" height="8"/></symbol>
              </defs>
              <rect x="-12" y="-8" width="24" height="16" fill="red" clip-path="url(#left)"/>
              <use href="#other" x="1" y="-4" width="6" height="8" fill="blue"/>
            </svg>
            """
        let source = Data(text.utf8)
        let vector = try SVGArtwork.parse(source)
        XCTAssertEqual(vector.omitted, ["foreignObject"])
        let raster = NSBitmapImageRep(cgImage: try SVGArtwork.render(source).image)
        let painted = try XCTUnwrap(raster.colorAt(x: 8, y: 16)?.usingColorSpace(.deviceRGB))
        let clipped = try XCTUnwrap(raster.colorAt(x: 40, y: 16)?.usingColorSpace(.deviceRGB))
        let reused = try XCTUnwrap(raster.colorAt(x: 30, y: 16)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(painted.redComponent, 0.9)
        XCTAssertGreaterThan(painted.alphaComponent, 0.9)
        XCTAssertLessThan(clipped.alphaComponent, 0.05)
        XCTAssertGreaterThan(reused.blueComponent, 0.9)
        XCTAssertGreaterThan(reused.alphaComponent, 0.9)
    }

    func testRenderedHeadingTextRangePointsPastMarkdownMarkers() async throws {
        let source = "\u{FEFF}---\r\nname: try\r\n---\r\n## Destination 👩‍🚀\r\n\r\n**Strong** paragraph."
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let headingRange = original.range(of: "## Destination 👩‍🚀")
        let headingIndex = try XCTUnwrap(document.sourceIndex.block(containing: headingRange))
        let heading = document.blocks[headingIndex]
        XCTAssertEqual(heading.sourceRange, headingRange)
        guard case .heading(_, let title, _) = heading.content, case .text(_, let headingText) = title.first
        else { return XCTFail("Expected original heading text") }
        XCTAssertEqual(headingText, original.range(of: "Destination 👩‍🚀"),
                       "Double-click navigation must not position the caret on heading markers")
        let paragraph = try XCTUnwrap(document.blocks.first {
            if case .paragraph = $0.content { return true }
            return false
        })
        guard case .paragraph(let inline) = paragraph.content, case .strong(let children) = inline.first,
              case .text(_, let strongText) = children.first
        else { return XCTFail("Expected bold text in the original paragraph") }
        XCTAssertEqual(strongText, original.range(of: "Strong"))
    }

    func testOriginalBlockIndexTracksRepeatedHeadingsUnicodeAndExtractedFootnotes() async throws {
        let source = """
            # Same 🧪

            第一段 e\u{301} and $x^2$.

            # Same 🧪

            第二段[^note] with 👩‍💻.

            [^note]: 真实脚注
            """
        let document = try await MarkdownDocument.parse(source)
        let index = document.sourceIndex
        let nsSource = source as NSString
        for (text, number) in [("# Same 🧪", 0), ("第一段 e\u{301}", 0),
                               ("# Same 🧪", 1), ("第二段[^note]", 0),
                               ("[^note]: 真实脚注", 0)] {
            let first = nsSource.range(of: text)
            let match = number == 0 ? first : nsSource.range(
                of: text, options: [], range: NSRange(
                    location: NSMaxRange(first), length: nsSource.length - NSMaxRange(first)
                )
            )
            let mapped = try XCTUnwrap(index.block(atUTF16Offset: match.location))
            let sourceRange = try XCTUnwrap(document.blocks[mapped].sourceRange)
            XCTAssertTrue(sourceRange.location <= match.location
                          && match.location < NSMaxRange(sourceRange),
                          "The source index must resolve the original UTF-16 containing block")
        }
    }

    func testOriginalUTF16BlockRangesSurviveFrontMatterCRLFMathAndFootnotes() async throws {
        let heading = "# 👩‍🚀 中文 Café"
        let paragraph = "e\u{301}moji 😀\tmath $a_b$ and [^note]."
        let definition = "[^note]: 原文 🍵"
        let source = "\u{FEFF}---\r\nname: 位置\r\n---\r\n" + heading
            + "\r\n\r\n" + paragraph + "\r\n\r\n" + definition + "\r\n"
        let document = try await MarkdownDocument.parse(source)
        let nsSource = source as NSString
        for (label, original) in [
            ("heading", heading), ("paragraph", paragraph), ("note", definition)
        ] {
            let expected = nsSource.range(of: original)
            XCTAssertNotEqual(expected.location, NSNotFound)
            let block: MarkdownDocument.Block?
            if label == "note" {
                block = document.blocks.first { $0.anchor == "fn-note" }
            } else {
                block = document.blocks.first { $0.line == (label == "heading" ? 4 : 6) }
            }
            let mapped = try XCTUnwrap(block?.sourceRange,
                                       "Missing original range for \(label)")
            XCTAssertEqual(mapped, expected,
                           "The \(label) range must index the untouched UTF-16 file, not the rewritten AST")
            XCTAssertEqual(nsSource.substring(with: mapped), original)
        }
        XCTAssertEqual(document.blocks.first(where: { $0.anchor != nil })?.line, 4)
        XCTAssertTrue(document.blocks.contains {
            if case .mathBlock = $0.content { return true }
            if case .paragraph(let inline) = $0.content {
                return inline.contains { if case .math = $0 { return true }; return false }
            }
            return false
        }, "The original-coordinate projection must not change math rendering")
    }

    func testMarkdownFileSoftBreaksBecomeSpacesAndExplicitBreaksStayNewlines() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = ["软", "换行  ", "双空格\\", "反斜杠"].joined(separator: ending)
            let document = try await MarkdownDocument.parse(source)
            guard case .paragraph(let inline) = document.blocks.first?.content else {
                return XCTFail("Expected the original paragraph")
            }
            XCTAssertEqual(String(MarkdownNativeText.attributed(inline).characters), "软 换行\n双空格\n反斜杠")
        }
    }

    func testGitHubAlertsRequireAnUnescapedStandaloneMarkerInATopLevelQuote() async throws {
        let tags = ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"]
        let source = tags.map { "> [!\($0)]\n> **中文 \($0)**" }.joined(separator: "\n\n")
            + "\n\n> [!UNKNOWN]\n> 普通引用"
            + "\n\n> [!NOTE] trailing\n> 普通引用"
            + "\n\n> \\[!NOTE]\n> 转义"
            + "\n\n> > [!NOTE]\n> > 嵌套引用"
            + "\n\n```markdown\n> [!NOTE]\n> 代码\n```"
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.blocks.count, tags.count + 5)
        for (block, tag) in zip(document.blocks, tags) {
            guard case .alert(let kind, let children) = block.content,
                  case .paragraph(let inline) = children.first else {
                return XCTFail("The top-level \(tag) quote should render as an alert")
            }
            XCTAssertEqual(kind.rawValue, "[!\(tag)]")
            XCTAssertEqual(String(MarkdownNativeText.attributed(inline).characters), "中文 \(tag)")
            XCTAssertNotNil(block.sourceRange)
        }
        for block in document.blocks.dropFirst(tags.count).dropLast() {
            guard case .quote = block.content else { return XCTFail("Keep ordinary quotes as quotes") }
        }
        guard case .code = document.blocks.last?.content else { return XCTFail("Keep fenced markup literal") }
    }

    func testEscapedTextAndEntitiesRetainIndividualOriginalTokenRanges() async throws {
        let source = #"A \* B & no &amp; C &#x1F680; 末"#
        let expected = [("A ", "A "), ("*", #"\*"#), (" B & no ", " B & no "), ("&", "&amp;"),
                        (" C ", " C "), ("🚀", "&#x1F680;"), (" 末", " 末")]
        let original = source as NSString
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let inline) = document.blocks.first?.content else {
            return XCTFail("Expected a literal paragraph")
        }
        XCTAssertEqual(String(MarkdownNativeText.attributed(inline).characters), "A * B & no & C 🚀 末")
        XCTAssertEqual(inline.count, expected.count)
        for (node, (displayed, raw)) in zip(inline, expected) {
            guard case .text(let value, let range) = node else { return XCTFail("Expected text") }
            XCTAssertEqual(value, displayed)
            XCTAssertEqual(range, original.range(of: raw))
        }
    }

    func testMultilineInlineCodePreservesEachGlyphsOriginalUTF16Range() async throws {
        let source = "before `abc\r\n🚀` after"
        let original = source as NSString
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let inline) = document.blocks.first?.content else {
            return XCTFail("Expected a paragraph containing a multiline code span")
        }
        let runs = inline.compactMap { node -> (String, NSRange?)? in
            if case .code(let value, let range) = node { return (value, range) }
            return nil
        }
        XCTAssertEqual(runs.map(\.0).joined(), "abc 🚀")
        XCTAssertEqual(runs.count, 3)
        for (run, expected) in zip(runs, ["abc", "\r\n", "🚀"]) {
            XCTAssertEqual(run.1, original.range(of: expected),
                           "Each rendered code run must locate its own original source bytes")
        }
    }

    func testInlineCodeBacktickPayloadDoesNotPointAtOpeningDelimiter() async throws {
        let source = "before `` ` `` after"
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let inline) = document.blocks.first?.content,
              let node = inline.first(where: {
                  if case .code = $0 { return true }
                  return false
              }),
              case .code(let value, let location) = node else {
            return XCTFail("Expected a code span containing a literal backtick")
        }
        XCTAssertEqual(value, "`")
        let payload = (source as NSString).range(of: " ` ")
        XCTAssertNotEqual(payload.location, NSNotFound)
        XCTAssertEqual(location, NSRange(location: payload.location + 1, length: 1),
                       "The opening fence is not the visible code glyph")
    }

    func testInlineCodeMapsVisibleGlyphsToOriginalUTF16AfterDelimitersAndRewrites() async throws {
        let source = "\u{FEFF}---\r\nname: source\r\n---\r\n"
            + "普通 `🧪` 和 **`` 🚀中文 ``** then $x$ and [^note].\r\n\r\n"
            + "[^note]: reminder"
        let original = source as NSString
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let inline) = document.blocks.dropFirst().first?.content else {
            return XCTFail("Expected paragraph after front matter")
        }
        let direct = try XCTUnwrap(inline.first {
            if case .code = $0 { return true }
            return false
        })
        guard case .code(let first, let firstRange) = direct else {
            return XCTFail("Expected inline code")
        }
        XCTAssertEqual(first, "🧪")
        XCTAssertEqual(firstRange, original.range(of: first))

        let strong = try XCTUnwrap(inline.first {
            if case .strong = $0 { return true }
            return false
        })
        guard case .strong(let children) = strong,
              case .code(let nested, let nestedRange) = children.first else {
            return XCTFail("Expected nested code")
        }
        XCTAssertEqual(nested, "🚀中文")
        XCTAssertEqual(nestedRange, original.range(of: nested))
    }

    func testInlineSourceRangesSurviveCombinedMathFootnotesAndUnicode() async throws {
        let paragraph = "首段 $x_y$ **e\u{301}中文** 脚注[^note] 最后 👩‍🚀。"
        let source = "\u{FEFF}---\r\nname: text\r\n---\r\n\(paragraph)\r\n\r\n[^note]: 注释"
        let document = try await MarkdownDocument.parse(source)
        let location = (source as NSString).range(of: "首段 ").location
        let body = try XCTUnwrap(document.sourceIndex.block(atUTF16Offset: location))
        guard case .paragraph(let inline) = document.blocks[body].content else {
            return XCTFail("Expected the original prose block")
        }
        let original = source as NSString
        let bold = try XCTUnwrap(inline.first {
            if case .strong = $0 { return true }
            return false
        })
        guard case .strong(let children) = bold, case .text(let label, let sourceRange) = children.first else {
            return XCTFail("Expected the inner text of the strong node")
        }
        XCTAssertEqual(label, "e\u{301}中文")
        XCTAssertEqual(sourceRange, original.range(of: label))
        guard case .text(let tail, let tailRange) = inline.last else {
            return XCTFail("Expected text following the footnote reference")
        }
        XCTAssertEqual(tail, " 最后 👩‍🚀。")
        XCTAssertEqual(tailRange, original.range(of: tail))
        let leading = try XCTUnwrap(inline.first)
        guard case .text(let prefix, let prefixRange) = leading else {
            return XCTFail("Expected the text before the formula")
        }
        XCTAssertEqual(prefix, "首段 ")
        XCTAssertEqual(prefixRange, original.range(of: prefix))
    }

    func testMarkdownRewriteMapsUnchangedTextSyntheticTokensAndDeletionEdges() throws {
        let original = "🛰️ $x$ 中文 [^n]\r\n[^n]: text\r\nNext"
        let bytes = Array(original.utf8)
        func span(_ needle: String, in text: String) throws -> Range<Int> {
            let match = try XCTUnwrap(text.range(of: needle))
            let start = text.utf8.distance(from: text.startIndex, to: match.lowerBound)
            return start..<text.utf8.distance(from: text.startIndex, to: match.upperBound)
        }
        let math = try span("$x$", in: original)
        let reference = try span("[^n]", in: original)
        let definition = try span("[^n]: text", in: original)
        let rewrite = MarkdownSourceRewrite(original, replacing: [
            .init(bytes: math, text: "MATH_TOKEN"),
            .init(bytes: reference, text: "[1](#note)"),
            .init(bytes: definition, text: "")
        ])
        XCTAssertEqual(rewrite.source, "🛰️ MATH_TOKEN 中文 [1](#note)\r\n\r\nNext")
        for (visible, raw) in [("🛰️", "🛰️"), ("中文", "中文"), ("TOKEN", "$x$"),
                               ("[1](#note)", "[^n]"), ("Next", "Next")] {
            let mapped = try XCTUnwrap(rewrite.originalBytes(for: span(visible, in: rewrite.source)))
            XCTAssertEqual(String(decoding: bytes[mapped], as: UTF8.self), raw)
        }
        let next = try span("Next", in: rewrite.source)
        let deletion = next.lowerBound - 2
        XCTAssertEqual(rewrite.originalBytes(for: (deletion - 2)..<deletion),
                       (definition.lowerBound - 2)..<definition.lowerBound)
        XCTAssertEqual(rewrite.originalBytes(for: deletion..<(deletion + 2)),
                       definition.upperBound..<(definition.upperBound + 2))
    }

    func testMarkdownCoordinatesDistinguishUnicodeSeparatorsFromSourceLineEndings() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            for separator in ["\u{0085}", "\u{2028}", "\u{2029}", "\u{000B}", "\u{000C}"] {
                let body = "First\(separator)still the same Markdown line."
                let heading = "## Destination 👩‍🚀"
                let paragraph = "Use $x^2$ and [^note]."
                let note = "[^note]: 中文 👩‍🚀"
                let source = [body, "", heading, "", paragraph, "", note].joined(separator: ending)
                let original = source as NSString
                let document = try await MarkdownDocument.parse(source)
                for text in [body, heading, paragraph, note] {
                    let expected = original.range(of: text)
                    let block = document.blocks.first { $0.sourceRange == expected }
                    XCTAssertNotNil(block, "Expected untouched source range for \(text.debugDescription)")
                }
                XCTAssertEqual(document.blocks.first { $0.anchor == "destination-\u{200D}" }?.line, 3)
                XCTAssertNotNil(document.blocks.first { $0.anchor == "fn-note" })
                XCTAssertTrue(document.blocks.contains {
                    guard case .paragraph(let inline) = $0.content else { return false }
                    return inline.contains { if case .math("x^2", display: false, source: _) = $0 { true } else { false } }
                })
            }
        }
    }

    func testOriginalRangesKeepNestedListQuoteAndMultilineFootnoteContent() async throws {
        let source = """
            # Title

            > Quote 🌏
            > still quoted

            - **item** with `code`
            - next

            Footnote[^deep].

            [^deep]: First line
                second line with e\u{301}
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        for label in ["> Quote 🌏\n> still quoted",
                      "- **item** with `code`\n- next\n",
                      "Footnote[^deep].",
                      "[^deep]: First line\n    second line with e\u{301}"] {
            let expected = original.range(of: label)
            XCTAssertNotEqual(expected.location, NSNotFound)
            let match = document.blocks.first {
                guard let range = $0.sourceRange else { return false }
                return range.location == expected.location
            }
            let range = try XCTUnwrap(match?.sourceRange, "No original mapping for \(label)")
            XCTAssertEqual(range, expected)
        }
    }

    func testStaticPNGJPEGHEICAndWebPUseNativeImageIODecoding() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let source = try XCTUnwrap(context.makeImage())
        for codec in [UTType.png, .jpeg, .heic] {
            let bytes = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                bytes, codec.identifier as CFString, 1, nil
            ), "ImageIO must encode \(codec.identifier) on this Mac")
            CGImageDestinationAddImage(destination, source, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination), codec.identifier)
            let picture = try MarkdownPicture.decode(bytes as Data)
            XCTAssertEqual(picture.poster.width, 16, codec.identifier)
            XCTAssertEqual(picture.poster.height, 16, codec.identifier)
            XCTAssertNil(picture.animation, codec.identifier)
        }
        // macOS decodes WebP but has no WebP ImageIO encoder. This 16px
        // lossless image is a complete static fixture, not an external dependency.
        let webp = try XCTUnwrap(Data(base64Encoded:
            "UklGRhwAAABXRUJQVlA4TA8AAAAvD8ADAAcQ9Y/+ByKi/wEA"
        ))
        let picture = try MarkdownPicture.decode(webp)
        XCTAssertEqual(picture.poster.width, 16)
        XCTAssertEqual(picture.poster.height, 16)
        XCTAssertNil(picture.animation)
    }

    func testJPEGNeedsThePrimaryImageEndMarkerNotAnEmbeddedThumbnail() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.3, green: 0.8, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        let image = try XCTUnwrap(context.makeImage())
        func jpeg(progressive: Bool) throws -> Data {
            let bytes = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                bytes, UTType.jpeg.identifier as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, image, [
                kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: progressive],
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            XCTAssertGreaterThan(bytes.length, 2)
            return bytes as Data
        }
        let embedded = try jpeg(progressive: false)
        let length = embedded.count + 2
        let applicationSegment = Data([0xff, 0xef, UInt8(length >> 8), UInt8(length & 0xff)]) + embedded
        for progressive in [false, true] {
            let primary = try jpeg(progressive: progressive)
            XCTAssertEqual(Array(primary.suffix(2)), [0xff, 0xd9])
            let frameMarker: UInt8 = progressive ? 0xc2 : 0xc0
            XCTAssertNotNil(primary.range(of: Data([0xff, frameMarker])))
            let merged = primary.prefix(2) + applicationSegment + primary.dropFirst(2)
            let complete = merged + Data("trailing camera data".utf8)
            let picture = try MarkdownPicture.decode(complete)
            XCTAssertEqual(picture.poster.width, 96)
            XCTAssertEqual(picture.poster.height, 64)
            for shortened in [Data(merged.dropLast()), Data(merged.dropLast(2)),
                              Data(merged.prefix(applicationSegment.count + 2))] {
                XCTAssertThrowsError(try MarkdownPicture.decode(shortened)) { error in
                    XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile)
                }
            }
        }
    }

    func testGIFFramesHonorTimingAndAnimationBudget() async throws {
        func frame(_ color: CGColor, width: Int = 16, height: Int = 16) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return try XCTUnwrap(context.makeImage())
        }

        let red = try frame(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        let blue = try frame(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-gif-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func animatedGIF(frameCount: Int, at path: URL,
                         images: (CGImage, CGImage)? = nil) throws -> Data {
            let pair = images ?? (red, blue)
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
                path as CFURL, UTType.gif.identifier as CFString, frameCount, nil
            ))
            for index in 0..<frameCount {
                let properties = [
                    kCGImagePropertyGIFDictionary: [
                        kCGImagePropertyGIFDelayTime: index.isMultiple(of: 2) ? 0.2 : 0.6
                    ]
                ] as CFDictionary
                CGImageDestinationAddImage(destination, index.isMultiple(of: 2) ? pair.0 : pair.1, properties)
            }
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return try Data(contentsOf: path)
        }

        let picture = try MarkdownPicture.decode(animatedGIF(frameCount: 2, at: root.appending(path: "animated.gif")))
        let frames = try await XCTUnwrap(picture.animation).prepare()
        XCTAssertEqual(frames.count, 2)
        let first = try await frames.read(0)
        let second = try await frames.read(1)
        XCTAssertEqual(first.seconds, 0.2, accuracy: 0.01)
        XCTAssertEqual(second.seconds, 0.6, accuracy: 0.01)
        let single = try MarkdownPicture.decode(animatedGIF(frameCount: 1, at: root.appending(path: "single.gif")))
        XCTAssertNil(single.animation)
        let capped = try MarkdownPicture.decode(animatedGIF(frameCount: 32, at: root.appending(path: "32.gif")))
        let cappedFrames = try await XCTUnwrap(capped.animation).prepare()
        XCTAssertEqual(cappedFrames.count, 32)

        let overBudget = try MarkdownPicture.decode(animatedGIF(
            frameCount: 33, at: root.appending(path: "oversized-animation.gif")
        ))
        XCTAssertNil(overBudget.animation,
                      "More than 32 GIF frames must degrade to a static poster")
        XCTAssertEqual(overBudget.poster.width, 16)
        for (count, width, height, pixels) in [(8, 999, 1001, 7_999_992), (8, 1000, 1000, 8_000_000),
                                               (10, 863, 927, 8_000_010)] {
            XCTAssertEqual(count * width * height, pixels)
            let large = try frame(CGColor(red: 1, green: 0, blue: 0, alpha: 1), width: width, height: height)
            let boundary = try MarkdownPicture.decode(animatedGIF(
                frameCount: count, at: root.appending(path: "\(pixels).gif"), images: (large, large)
            ))
            if pixels > 8_000_000 {
                XCTAssertNil(boundary.animation)
            } else {
                let frames = try await XCTUnwrap(boundary.animation).prepare()
                XCTAssertEqual(frames.count, count)
            }
            XCTAssertEqual(boundary.poster.width, width)
            XCTAssertEqual(boundary.poster.height, height)
        }
        XCTAssertThrowsError(try MarkdownPicture.decode(Data("not an image".utf8)))
    }

    func testGIFPartialFramesPreserveTransparencyAndHonorBothDisposalModes() async throws {
        let gif = try XCTUnwrap(Data(base64Encoded: """
            R0lGODlhBgAEAPAAAAAAAP8AACH/C05FVFNDQVBFMi4wAwEAAAAh+QQFDAAAACwAAAAABgAEAAACBYQfcctbACH5BAwWAAAALAMAAQABAAEAgAD/AAAAAAICRAEAIfkECCAAAAAsBAABAAEAAQCAAAD/AAAAAgJEAQAh+QQEKgAAACwFAAEAAQABAID//wAAAAACAkQBADs=
            """))
        let picture = try MarkdownPicture.decode(gif)
        let inline = try await XCTUnwrap(picture.animation).prepare()
        XCTAssertEqual(inline.count, 4)
        let source = try XCTUnwrap(RasterPreview.source(gif))
        let expectedPixels = [
            ["red", "clear", "clear", "clear"],
            ["red", "green", "clear", "clear"],
            ["red", "clear", "blue", "clear"],
            ["red", "clear", "clear", "yellow"],
        ]
        for index in [3, 1, 2, 0] {
            let frame = try RasterPreview.gifFrame(source, at: index, maximumDimension: 8)
            XCTAssertEqual(frame.image.width, 6)
            XCTAssertEqual(frame.image.height, 4)
            XCTAssertEqual(frame.seconds, [0.12, 0.22, 0.32, 0.42][index], accuracy: 0.001)
            let inlineFrame = try await inline.read(index)
            XCTAssertEqual(inlineFrame.seconds, frame.seconds)
            XCTAssertEqual(inlineFrame.image.width, frame.image.width)
            XCTAssertEqual(inlineFrame.image.height, frame.image.height)
            let bitmap = NSBitmapImageRep(cgImage: inlineFrame.image)
            let row = try [0, 3, 4, 5].map { column -> String in
                let color = try XCTUnwrap(bitmap.colorAt(x: column, y: 1)?.usingColorSpace(.sRGB))
                if color.alphaComponent < 0.01 { return "clear" }
                switch (color.redComponent > 0.8, color.greenComponent > 0.8, color.blueComponent > 0.8) {
                case (true, false, false): return "red"
                case (false, true, false): return "green"
                case (false, false, true): return "blue"
                case (true, true, false): return "yellow"
                default: return "unexpected"
                }
            }
            XCTAssertEqual(row, expectedPixels[index])
        }
    }

    func testGIFKeepsEncodedLongPauseAndRateLimitsZeroAndShortFrames() async throws {
        let bytes = try gifDelayFixture()
        let source = try XCTUnwrap(RasterPreview.source(bytes))
        XCTAssertEqual(RasterPreview.gifFrameCount(source), 3)
        for (index, seconds) in [12.5, 0.04, 0.04].enumerated() {
            let frame = try RasterPreview.gifFrame(source, at: index, maximumDimension: 8)
            XCTAssertEqual(frame.seconds, seconds, accuracy: 0.0001)
        }
        let inline = try MarkdownPicture.decode(bytes)
        let frames = try await XCTUnwrap(inline.animation).prepare()
        var timings: [TimeInterval] = []
        for index in 0..<frames.count { timings.append(try await frames.read(index).seconds) }
        XCTAssertEqual(timings, [12.5, 0.04, 0.04])
    }

    func testGIFTruncatedFrameNeverPublishesPartialPixels() throws {
        let bytes = try gifDelayFixture()
        let source = try XCTUnwrap(RasterPreview.source(Data(bytes.dropLast(4))))
        XCTAssertEqual(try RasterPreview.gifFrame(source, at: 1, maximumDimension: 8).image.width, 4)
        XCTAssertThrowsError(try RasterPreview.gifFrame(source, at: 2, maximumDimension: 8))
    }

    func testGIFMissingMiddleFrameDataKeepsThePosterInBothViewers() async throws {
        var bytes = try gifDelayFixture()
        var withComment = bytes
        let descriptorInsideComment: [UInt8] = [0x2c, 0, 0, 0, 0, 4, 0, 4, 0, 0, 2, 0]
        withComment.insert(contentsOf: [0x21, 0xfe, UInt8(descriptorInsideComment.count)]
                           + descriptorInsideComment + [0], at: 19)
        let withIgnoredComment = try MarkdownPicture.decode(withComment)
        let validFrames = try await XCTUnwrap(withIgnoredComment.animation).prepare()
        XCTAssertEqual(validFrames.count, 3)

        let middleData = 0x58..<0x5e
        XCTAssertEqual(Array(bytes[middleData]), [4, 0x84, 0x8f, 0x09, 0x05, 0])
        bytes.replaceSubrange(middleData, with: [0])
        let source = try XCTUnwrap(RasterPreview.source(bytes))
        XCTAssertEqual(RasterPreview.gifFrameCount(source), 3, "The malformed frame must be followed by another frame")
        let inline = try MarkdownPicture.decode(bytes)
        XCTAssertNil(inline.animation)
        XCTAssertEqual(inline.poster.width, 4)

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Missing middle.gif")
        try bytes.write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        file.loadIfNeeded()
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in file.gifFramesRequest() != nil }, object: nil)
        await fulfillment(of: [loaded], timeout: 5)
        let request = try XCTUnwrap(file.gifFramesRequest())
        let playback = try XCTUnwrap(file.gifPlayback)
        let running = Task { await playback.play(automaticallyPlays: true, load: request) }
        defer { running.cancel() }
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            playback.failed || playback.image != nil
        }, object: nil)
        await fulfillment(of: [settled], timeout: 3)
        XCTAssertTrue(playback.failed)
        XCTAssertNil(playback.image)
        guard case .image(let preview) = file.content else { return XCTFail("The valid poster must stay visible") }
        XCTAssertEqual(preview.poster.width, 4)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testGIFPlaybackDefaultsToTheSystemAnimationPreferenceAndRespectsManualControl() async throws {
        let playback = GIFPlayback()
        XCTAssertFalse(playback.isPaused(automaticallyPlays: true))
        XCTAssertTrue(playback.isPaused(automaticallyPlays: false))
        await playback.play(automaticallyPlays: false) {
            XCTFail("A disabled automatic animation must not request frame data")
            throw CocoaError(.fileReadUnknown)
        }
        XCTAssertNil(playback.image)
        XCTAssertFalse(playback.failed)

        playback.togglePause(automaticallyPlays: false)
        XCTAssertFalse(playback.isPaused(automaticallyPlays: false),
                       "Explicit Resume must work even when automatic playback is disabled")
        let source = try XCTUnwrap(RasterPreview.source(gifDelayFixture()))
        let frame = try RasterPreview.gifFrame(source, at: 0, maximumDimension: 8)
        let prefetched = expectation(description: "Explicit playback prefetches a real GIF frame")
        let stopped = expectation(description: "Explicit pause cancels the running task")
        let task = Task {
            await playback.play(automaticallyPlays: false) {
                GIFPlayback.Frames(count: 3) { index in
                    if index != 0 { prefetched.fulfill() }
                    return frame
                }
            }
            stopped.fulfill()
        }
        defer { task.cancel() }
        await fulfillment(of: [prefetched], timeout: 2)
        XCTAssertTrue(playback.image === frame.image)
        playback.togglePause(automaticallyPlays: false)
        XCTAssertTrue(playback.isPaused(automaticallyPlays: false))
        XCTAssertTrue(playback.isPaused(automaticallyPlays: true))
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertTrue(playback.image === frame.image, "Pausing preserves the displayed frame")
        playback.reset()
        XCTAssertNil(playback.image)
        XCTAssertFalse(playback.isPaused(automaticallyPlays: true))
        XCTAssertTrue(playback.isPaused(automaticallyPlays: false))
    }

    func testInlineGIFStartsFromTheAcceptedBytesAfterItsFileChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "picture.gif")
        let bytes = try gifDelayFixture()
        try bytes.write(to: file)
        let resource = PreviewResource(path: root.appending(path: "README.md").path,
                                       directory: root.path, backend: LocalWorkspaceBackend.shared)
        let picture = try await resource.picture(XCTUnwrap(URL(string: "picture.gif")))
        let animation = try XCTUnwrap(picture.animation)
        var replacement = bytes
        replacement.replaceSubrange(0x58..<0x5e, with: [0])
        try replacement.write(to: file, options: .atomic)
        let updated = try await resource.picture(XCTUnwrap(URL(string: "picture.gif")))
        XCTAssertNil(updated.animation, "The changed malformed animation must not be accepted")
        let accepted = try await animation.prepare()
        XCTAssertEqual(accepted.count, 3)
        let first = try await accepted.read(0)
        XCTAssertEqual(first.seconds, 12.5)
        let later = try await accepted.read(2)
        XCTAssertEqual(later.image.width, 4)
        XCTAssertEqual(try Data(contentsOf: file), replacement)
    }

    func testGIFResetCancelsLongHoldAndItsSuspendedPrefetch() async throws {
        let source = try XCTUnwrap(RasterPreview.source(gifDelayFixture()))
        let initial = try RasterPreview.gifFrame(source, at: 0, maximumDimension: 8)
        let playback = GIFPlayback()
        let decoding = expectation(description: "First frame is holding while the next frame decodes")
        let cancelled = expectation(description: "Reset cancels prefetched frame")
        let stopped = expectation(description: "Reset releases the playback task")
        let task = Task {
            await playback.play(automaticallyPlays: true) {
                GIFPlayback.Frames(count: 3) { index in
                    if index == 0 { return initial }
                    decoding.fulfill()
                    do {
                        try await Task.sleep(for: .seconds(20))
                    } catch is CancellationError {
                        cancelled.fulfill()
                    }
                    return initial
                }
            }
            stopped.fulfill()
        }
        defer { task.cancel() }
        await fulfillment(of: [decoding], timeout: 2)
        XCTAssertTrue(playback.image === initial.image)
        playback.reset()
        await fulfillment(of: [cancelled, stopped], timeout: 1)
        XCTAssertNil(playback.image)
        XCTAssertFalse(playback.failed)
    }

    func testCancelledGIFRestartDoesNotInterruptTheCurrentPlayback() async throws {
        let source = try XCTUnwrap(RasterPreview.source(gifDelayFixture()))
        let red = try RasterPreview.gifFrame(source, at: 0, maximumDimension: 8).image
        let green = try RasterPreview.gifFrame(source, at: 1, maximumDimension: 8).image
        let playback = GIFPlayback()
        let prefetch = expectation(description: "Active playback reaches its first frame")
        let active = Task {
            await playback.play(automaticallyPlays: true) {
                GIFPlayback.Frames(count: 2) { index in
                    if index == 0 { return RasterPreview.GIFFrame(image: red, seconds: 0.6) }
                    prefetch.fulfill()
                    return RasterPreview.GIFFrame(image: green, seconds: 10)
                }
            }
        }
        defer { active.cancel() }
        await fulfillment(of: [prefetch], timeout: 2)
        XCTAssertTrue(playback.image === red)
        let stale = Task {
            await playback.play(automaticallyPlays: true) {
                XCTFail("A cancelled mount cannot start a new read")
                throw CancellationError()
            }
        }
        stale.cancel()
        await stale.value
        let advances = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in playback.image === green }, object: nil
        )
        await fulfillment(of: [advances], timeout: 2)
    }

    private func gifDelayFixture() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: """
            R0lGODlhBAAEAPAAAP8AAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQA4gQAACwAAAAABAAEAAACBISPCQUAIfkEAAAAAAAsAAAAAAQABACAAP8AAAAAAgSEjwkFACH5BAABAAAALAAAAAAEAAQAgAAA/wAAAAIEhI8JBQA7
            """))
    }

    func testGIFRealSampleDecodesIndicesPastTheInlineAnimationBudget() throws {
        guard let root = ProcessInfo.processInfo.environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        let url = URL(fileURLWithPath: root).appending(path: "images/动画-34帧.gif")
        let bytes = try Data(contentsOf: url)
        let source = try XCTUnwrap(RasterPreview.source(bytes))
        XCTAssertEqual(RasterPreview.gifFrameCount(source), 34)
        XCTAssertNil(try MarkdownPicture.decode(bytes).animation)
        for (index, inside, outside) in [(33, 200, 35), (0, 35, 200), (32, 170, 35)] {
            let frame = try RasterPreview.gifFrame(source, at: index, maximumDimension: 320)
            XCTAssertEqual(frame.seconds, 0.12, accuracy: 0.001)
            XCTAssertEqual(frame.image.width, 320)
            XCTAssertEqual(frame.image.height, 192)
            let bitmap = NSBitmapImageRep(cgImage: frame.image)
            XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: inside, y: 90)).alphaComponent, 0.9)
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: outside, y: 90)).alphaComponent, 0.1)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testMediaStageUsesAuthorizedBytesAndRejectsUnboundedFiles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-audio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = root.appending(path: "Readme.md")
        try Data("# Audio".utf8).write(to: document)
        let audio = root.appending(path: "sound.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 8_000)
        do {
            let writer = try AVAudioFile(forWriting: audio, settings: format.settings)
            try writer.write(from: buffer)
        }
        // Stage a finalized WAV rather than a snapshot of a writer's still-open header.
        XCTAssertEqual(try AVAudioFile(forReading: audio).length, 8_000)
        let resource = PreviewResource(
            path: document.path, directory: root.path, backend: LocalWorkspaceBackend.shared
        )
        let staged = try await MarkdownMedia.stage(try XCTUnwrap(URL(string: "sound.wav")), from: resource)
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        XCTAssertNotEqual(staged, audio)
        XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: audio))
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: staged.deletingLastPathComponent().path
        )[.posixPermissions] as? Int)
        XCTAssertEqual(permissions & 0o077, 0,
                       "The staged file must reside in a private directory")
        let playable = try await NativeMedia.open(staged.path)
        XCTAssertEqual(playable.kind, .audio)

        let tooBig = root.appending(path: "oversized.wav")
        XCTAssertTrue(FileManager.default.createFile(atPath: tooBig.path, contents: nil))
        let handle = try FileHandle(forWritingTo: tooBig)
        try handle.truncate(atOffset: UInt64((64 << 20) + 1))
        try handle.close()
        for rawURL in ["oversized.wav", "../secret.wav", "https://example.invalid/sound.wav",
                       "file:///etc/passwd", "unsupported.bin"] {
            do {
                _ = try await MarkdownMedia.stage(try XCTUnwrap(URL(string: rawURL)), from: resource)
                XCTFail("Media staging must reject \(rawURL)")
            } catch {
                // Rejection must happen before an unauthorized resource is staged.
            }
        }
    }

    func testRelativeImagesCannotFetchOutsideProject() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temporary.appendingPathComponent("repo")
        let assets = root.appendingPathComponent("assets")
        let docs = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let safe = assets.appendingPathComponent("image.bin")
        try Data("safe".utf8).write(to: safe)
        try Data("secret".utf8).write(to: temporary.appendingPathComponent("secret"))
        try FileManager.default.createSymbolicLink(at: assets.appendingPathComponent("escape"),
                                                     withDestinationURL: temporary.appendingPathComponent("secret"))
        let resource = PreviewResource(path: docs.appendingPathComponent("README.md").path,
                                        directory: root.path, backend: LocalWorkspaceBackend.shared)
        let approved = try await resource.read(try XCTUnwrap(URL(string: "../assets/image.bin")), maxBytes: 100)
        XCTAssertEqual(approved, Data("safe".utf8))
        for string in ["../../secret", "../assets/escape", "file:///etc/passwd",
                       "https://example.invalid/a.png", "javascript:alert(1)"] {
            do {
                _ = try await resource.read(try XCTUnwrap(URL(string: string)), maxBytes: 100)
                XCTFail("Forbidden resource read succeeded for \(string)")
            } catch {
                // Expected authorization rejection, not an empty successful read.
            }
        }
    }


    func testInvalidClosedFrontMatterRemainsVisible() async throws {
        let source = "---\nname: [invalid\n---\n# Main content"
        let document = try await MarkdownDocument.parse(source)
        XCTAssertNotNil(document.warning)
        let visible = String(describing: document.blocks.map(\.content))
        XCTAssertTrue(visible.contains("name: [invalid"),
                      "Malformed YAML must not silently discard user source in preview: \(visible)")
        XCTAssertTrue(visible.contains("Main content"))
    }

    func testFootnoteProtectionDoesNotInventImagesOrConsumeMath() async throws {
        let source = """
            Bang![^note] and $x[^note]$, $y[^math-only]$, [^a$b$] and [^note](other.md).

            [^note]: This is a note with **formatting**.
            [^math-only]: This definition must remain hidden.
            [^a$b$]: The dollar signs belong to the label.
            """
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let inline) = document.blocks.first?.content else {
            return XCTFail("Expected prose")
        }
        let references = inline.compactMap { node -> (MarkdownFootnoteLink, String)? in
            guard case .footnote(let link, let range?) = node else { return nil }
            return (link, (source as NSString).substring(with: range))
        }
        XCTAssertEqual(references.map(\.0), [
            .citation(name: .init("note"), number: 1, occurrence: 1),
            .citation(name: .init("a$b$"), number: 2, occurrence: 1)
        ])
        XCTAssertEqual(references.map(\.1), ["[^note]", "[^a$b$]"])
        XCTAssertFalse(inline.contains { if case .image = $0 { return true }; return false })
        let math = inline.compactMap { node -> (String, String)? in
            guard case .math(let latex, _, let range?) = node else { return nil }
            return (latex, (source as NSString).substring(with: range))
        }
        XCTAssertEqual(math.map(\.0), ["x[^note]", "y[^math-only]"])
        XCTAssertEqual(math.map(\.1), ["$x[^note]$", "$y[^math-only]$"])
        XCTAssertNil(document.navigationIndex.anchorTarget("fn-math-only"))
        XCTAssertNil(document.navigationIndex.anchorTarget("fnref-note-2"))
        XCTAssertTrue(inline.contains {
            if case .link("other.md", _, _) = $0 { return true }
            return false
        })
    }

    func testLiteralAndHiddenHTMLCannotInventReachableFootnotes() async throws {
        let source = """
            Before <script>[^script]</script> <style>[^style]</style> <iframe>[^frame]</iframe> <svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><title>[^svg]</title><rect width="20" height="20"/></svg> <strong>[^visible]</strong> [^visible].

            [^script]: hidden script [^nested]
            [^style]: hidden style
            [^frame]: hidden frame
            [^svg]: literal title
            [^nested]: unreachable descendant
            [^visible]: visible definition
            """
        let document = try await MarkdownDocument.parse(source)
        for name in ["script", "style", "frame", "svg", "nested"] {
            XCTAssertNil(document.navigationIndex.anchorTarget("fn-" + name), name)
        }
        let visible = MarkdownFootnoteName("visible")
        XCTAssertNotNil(document.footnoteFragments[.definition(visible)])
        XCTAssertNotNil(document.footnoteFragments[.reference(visible, 1)])
        XCTAssertNotNil(document.footnoteFragments[.reference(visible, 2)])
        XCTAssertNil(document.footnoteFragments[.reference(visible, 3)])
        guard let index = document.navigationIndex.anchorTarget("fn-visible")?.blockIndex,
              case .list(_, let start, _) = document.blocks[index].content else {
            return XCTFail("Missing visible definition")
        }
        XCTAssertEqual(start, 1)
    }

    func testFootnoteResolutionUsesActualLinkAndDisclosureOwnership() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "\u{FEFF}---", "title: Note", "---", "",
                "Before <a href=\"Guide.md\">[^owned]</a> [^visible].", "",
                "<details><summary>Notes</summary>", "", "Hidden until expanded [^folded].", "", "</details>", "",
                "[^owned]: not a separate link", "[^visible]: Visible note <script>[^discarded]</script> [^child].",
                "[^discarded]: not a visible descendant", "[^folded]: Folded note.", "[^child]: Child note."
            ].joined(separator: ending)
            let original = source as NSString
            let document = try await MarkdownDocument.parse(source)
            XCTAssertNil(document.navigationIndex.anchorTarget("fn-owned"))
            XCTAssertNil(document.navigationIndex.anchorTarget("fn-discarded"))
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "[^owned]"), from: document), "[^owned]")
            let folded = try XCTUnwrap(document.navigationIndex.anchorTarget("fnref-folded"))
            XCTAssertEqual(folded.disclosures.count, 1)
            XCTAssertFalse(folded.disclosures[0].initiallyOpen)
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "[^visible]"), from: document), "1")
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "[^child]"), from: document), "3")
            XCTAssertNotNil(document.navigationIndex.anchorTarget("fn-child"))
        }
    }

    func testFootnotesUseSuperscriptReferencesAndSeparatedDefinitionArea() async throws {
        let source = "Read this[^note] and another reference[^note].\n\n[^note]: A **rich** note."
        let document = try await MarkdownDocument.parse(source)
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Expected paragraph containing footnotes")
        }
        let rendered = MarkdownNativeText.attributed(inline, fragments: document.footnoteFragments)
        let references = rendered.runs.filter {
            $0.link?.fragment == "fn-note"
        }
        XCTAssertEqual(references.count, 2)
        for ref in references {
            XCTAssertGreaterThan(ref.baselineOffset ?? 0, 2,
                                 "GitHub-style footnote references must be superscript")
        }
        let regular = MarkdownNativeText.attributed([.link("#fn-note", [.text("1")])])
        XCTAssertNil(regular.runs.first?.baselineOffset,
                     "An explicit Markdown link to the note must remain normal link text")
        let index = try XCTUnwrap(document.blocks.firstIndex {
            $0.anchor == "fn-note"
        })
        XCTAssertGreaterThan(index, 0)
        if case .rule = document.blocks[index - 1].content {
            // Footnote section is visually separated from article content.
        } else {
            XCTFail("Footnotes must start after the native section separator")
        }
        guard case .list(ordered: true, start: 1, items: let items) = document.blocks[index].content,
              case .paragraph(let definition)? = items.first?.blocks.first else {
            return XCTFail("The footnote definition must use GitHub's ordered-list number")
        }
        XCTAssertTrue(definition.contains {
            if case .strong = $0 { return true }
            return false
        }, "Footnote definition must retain bold Markdown syntax rather than literal **")
    }

    func testFootnotesDoNotLinkEscapedReferences() async throws {
        let source = "A real[^same] and escaped \\[^same], with code `[^same]`.\n\n[^same]: Note"
        let document = try await MarkdownDocument.parse(source)
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Expected a paragraph")
        }
        let links = inline.filter { if case .footnote(.citation(let name, number: 1, occurrence: 1), _) = $0 { name == .init("same") } else { false } }
        XCTAssertEqual(links.count, 1, "Only the unescaped reference is a footnote")
        XCTAssertTrue(String(describing: inline).contains("[^same]"),
                      "Escaped reference must remain visible as literal text")
    }

    func testFootnotesResolveReferencesAndKeepCodeLiteral() async throws {
        let source = """
            Paragraph has a note[^ref] and the same note[^ref], then another[^second].

            [^second]: Another *formatted* note.
            [^ref]: Referenced **note**.
                Continued line.

            ```text
            [^fake]: Not a definition.
            And a literal [^ref].
            ```
            """
        let document = try await MarkdownDocument.parse(source)
        XCTAssertFalse(document.blocks.contains {
            if case .paragraph(let content) = $0.content {
                return String(describing: content).contains("[^second]:")
            }
            return false
        })
        let noteBlocks = document.blocks.filter { $0.anchor?.hasPrefix("fn-") == true }
        XCTAssertEqual(noteBlocks.count, 2, "Expected two distinct linked footnote blocks")
        XCTAssertEqual(noteBlocks.map(\.anchor), ["fn-ref", "fn-second"])
        guard case let .paragraph(inline) = document.blocks.first?.content else {
            return XCTFail("Missing reference paragraph")
        }
        let links = inline.compactMap { node -> MarkdownFootnoteLink? in
            guard case let .footnote(link, _) = node else { return nil }
            return link
        }
        XCTAssertEqual(links, [.citation(name: .init("ref"), number: 1, occurrence: 1),
                               .citation(name: .init("ref"), number: 1, occurrence: 2),
                               .citation(name: .init("second"), number: 2, occurrence: 1)])
        XCTAssertTrue(String(describing: noteBlocks).contains("Continued line"))
        XCTAssertTrue(document.blocks.contains {
            if case let .code(source, _, _) = $0.content { source.contains("[^fake]") }
            else { false }
        })
    }

    func testFootnoteLabelsUseUnicodeCaseFoldingWithoutCanonicalMerging() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "\u{FEFF}---", "title: 中文 🧪", "---", "",
                "Refs [^STRASSE] [^中文] [^a.b] [^a*b] [^é] [^e\u{301}] [^ς] [^σ].", "",
                "[^Straße]: German note.", "[^中文]: Chinese note.", "[^a.b]: Dot note.",
                "[^a*b]: Star note.", "[^é]: Composed note.", "[^e\u{301}]: Decomposed note.",
                "[^Σ]: Greek note."
            ].joined(separator: ending)
            let document = try await MarkdownDocument.parse(source)
            let names = ["strasse", "中文", "a.b", "a*b", "é", "e\u{301}", "σ"]
            let labels = ["[^STRASSE]", "[^中文]", "[^a.b]", "[^a*b]", "[^é]", "[^e\u{301}]", "[^ς]", "[^σ]"]
            let original = source as NSString
            let notes = document.blocks.filter { $0.anchor?.hasPrefix("fn-") == true }
            XCTAssertEqual(notes.map { Data(($0.anchor ?? "").utf8) }, names.map { Data("fn-\($0)".utf8) })
            for (index, label) in labels.enumerated() {
                let name = names[min(index, names.count - 1)]
                let fragment = index == labels.count - 1 ? "fnref-\(name)-2" : "fnref-\(name)"
                let target = try XCTUnwrap(document.navigationIndex.anchorTarget(fragment), fragment)
                let range = try XCTUnwrap(target.source)
                XCTAssertEqual(Data(original.substring(with: range).utf8), Data(label.utf8))
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), String(min(index + 1, names.count)))
                XCTAssertEqual(document.sourceIndex.block(containing: range), target.blockIndex)
            }
        }
    }

    func testFootnoteDefinitionsResolveTheirReferencesAndDiscardDuplicateBodies() async throws {
        let source = """
            Read[^parent] and again[^parent].

            [^parent]: First note references [^child] and [^child].

                **Nested** [^parent], code `[^child]`, escaped \\[^child].

            [^PARENT]: DUPLICATE_DEFINITION.

                DUPLICATE_CONTINUATION.

            [^child]: Second note references [^parent].

            Trailing text[^child].

            [^unused]: UNUSED_DEFINITION [^orphan].

            [^orphan]: ORPHAN_DEFINITION [^unused].
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let names = document.blocks.compactMap(\.anchor).filter { $0.hasPrefix("fn-") }
        XCTAssertEqual(names, ["fn-parent", "fn-child"])
        let visible = MarkdownSelectionText.fullSelection(in: document).flatMap {
            MarkdownSelectionText.copy($0, from: document)
        } ?? ""
        XCTAssertFalse(visible.contains("DUPLICATE_DEFINITION"))
        XCTAssertFalse(visible.contains("DUPLICATE_CONTINUATION"))
        XCTAssertFalse(visible.contains("UNUSED_DEFINITION"))
        XCTAssertTrue(visible.contains("First note references 2 and 2."))
        XCTAssertTrue(visible.contains("Nested 1, code [^child], escaped [^child]."))
        XCTAssertTrue(visible.contains("Second note references 1."))
        for (name, count) in [("parent", 4), ("child", 3)] {
            for occurrence in 1...count {
                let fragment = "fnref-\(name)" + (occurrence == 1 ? "" : "-\(occurrence)")
                let target = try XCTUnwrap(document.navigationIndex.anchorTarget(fragment), fragment)
                let range = try XCTUnwrap(target.source)
                XCTAssertEqual(original.substring(with: range), "[^\(name)]")
                XCTAssertEqual(document.sourceIndex.block(containing: range), target.blockIndex)
            }
            XCTAssertNil(document.navigationIndex.anchorTarget("fnref-\(name)-\(count + 1)"))
        }
        XCTAssertNil(document.navigationIndex.anchorTarget("fn-unused"))
        XCTAssertNil(document.navigationIndex.anchorTarget("fn-orphan"))
        XCTAssertFalse(visible.contains("ORPHAN_DEFINITION"))
    }

    func testFootnoteReferencesAcrossProseStructuresKeepExactRanges() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "# Heading[^中文]", "",
                "> Quote[^中文]", "> next[^中文]", "",
                "- List[^中文]", "  - nested[^中文]", "",
                "| A | B |", "|---|---|", "| [^中文] | [^中文] |", "",
                "Literal `[^中文]`, escaped \\[^中文], [^中文](other.md), [^missing].",
                "<span title=\"[^中文]\">HTML</span>", "",
                "[^中文]: First **formatted** note.", "",
                "[^bad name]: Invalid definition."
            ].joined(separator: ending)
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            for occurrence in 1...7 {
                let fragment = "fnref-中文" + (occurrence == 1 ? "" : "-\(occurrence)")
                let target = try XCTUnwrap(document.navigationIndex.anchorTarget(fragment), fragment)
                let range = try XCTUnwrap(target.source)
                XCTAssertEqual(original.substring(with: range), "[^中文]")
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), "1")
                XCTAssertEqual(document.sourceIndex.block(containing: range), target.blockIndex)
            }
            XCTAssertNil(document.navigationIndex.anchorTarget("fnref-中文-8"))
            XCTAssertNil(document.navigationIndex.anchorTarget("fn-bad name"))
            XCTAssertTrue(String(describing: document.blocks).contains("other.md"))
        }
    }

    func testDenseFootnoteGraphKeepsAllReferencesAndSourceCoordinates() async throws {
        let count = 1_000
        let references = (0..<count).map { "[^备注\($0)]" }
        let body = "Read " + (0..<5).map { _ in references.joined(separator: " ") }.joined(separator: " ")
        let definitions = (0..<count).map {
            "[^备注\($0)]: Note \($0) with [^备注\(($0 + 1) % count)]."
        }.joined(separator: "\n\n")
        let source = body + "\n\n" + definitions
        let start = ContinuousClock.now
        let document = try await MarkdownDocument.parse(source)
        print("SWIFTMARKDOWN_FOOTNOTE notes=\(count) references=\(count * 6) elapsed=\(start.duration(to: .now))")
        XCTAssertEqual(document.footnoteFragments.count, count * 7)
        for number in [0, count / 2, count - 1] {
            let name = "备注\(number)"
            let target = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-\(name)"))
            XCTAssertEqual(document.blocks[target.blockIndex].anchor, "fn-\(name)")
            for occurrence in [1, 5, 6] {
                let fragment = "fnref-\(name)" + (occurrence == 1 ? "" : "-\(occurrence)")
                let anchor = try XCTUnwrap(document.navigationIndex.anchorTarget(fragment), fragment)
                let range = try XCTUnwrap(anchor.source)
                XCTAssertEqual((source as NSString).substring(with: range), "[^\(name)]")
                XCTAssertEqual(document.sourceIndex.block(containing: range), anchor.blockIndex)
            }
        }
    }

    func testFootnoteDefinitionsFollowNativeContainerAndLazyContinuationRules() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "Read[^root], [^list], [^quote], [^child], [^empty].", "",
                "  [^root]: ROOT_NOTE",
                "ROOT_LAZY [^child]", "",
                "- LIST_BEFORE", "",
                "  [^list]: LIST_NOTE",
                "      LIST_CONTINUATION", "",
                "  LIST_AFTER [^root]", "",
                "> QUOTE_BEFORE", ">",
                "> [^quote]: QUOTE_NOTE",
                ">     QUOTE_CONTINUATION",
                "> QUOTE_LAZY", ">",
                "> QUOTE_AFTER", "",
                "[^child]: CHILD_NOTE", "",
                "[^empty]:", "",
                "    EMPTY_FIRST_PARAGRAPH", "",
                "    ```text", "    CODE_LITERAL [^not-defined]: keep me", "    ```", "",
                "TAIL_VISIBLE"
            ].joined(separator: ending)
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            let notes = ["root", "list", "quote", "child", "empty"]
            XCTAssertEqual(document.blocks.compactMap(\.anchor).filter { $0.hasPrefix("fn-") },
                           notes.map { "fn-\($0)" })
            for (name, text) in [
                ("root", "ROOT_NOTE"), ("root", "ROOT_LAZY"),
                ("list", "LIST_NOTE"), ("list", "LIST_CONTINUATION"),
                ("quote", "QUOTE_NOTE"), ("quote", "QUOTE_CONTINUATION"),
                ("quote", "QUOTE_LAZY"), ("child", "CHILD_NOTE"),
                ("empty", "EMPTY_FIRST_PARAGRAPH"), ("empty", "CODE_LITERAL")
            ] {
                let range = original.range(of: text)
                let target = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-\(name)"))
                XCTAssertEqual(document.sourceIndex.block(containing: range), target.blockIndex, text)
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), text, text)
            }
            for text in ["LIST_BEFORE", "LIST_AFTER", "QUOTE_BEFORE", "QUOTE_AFTER", "TAIL_VISIBLE"] {
                let range = original.range(of: text)
                let index = try XCTUnwrap(document.sourceIndex.block(containing: range), text)
                XCTAssertNil(document.blocks[index].anchor, text)
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), text, text)
            }
            let target = try XCTUnwrap(document.navigationIndex.anchorTarget("fnref-root-2"))
            XCTAssertEqual(original.substring(with: try XCTUnwrap(target.source)), "[^root]")
            XCTAssertNil(document.navigationIndex.anchorTarget("fn-not-defined"))
        }
    }

    func testNestedFootnoteDefinitionsHaveDisjointReadingOwnership() async throws {
        let source = """
            Read[^outer] and [^inner].

            [^outer]: OUTER_BEFORE

                [^inner]: INNER_NOTE

                    INNER_CONTINUATION

                OUTER_AFTER [^inner].

            END_BODY
            """
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let outer = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-outer")).blockIndex
        let inner = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-inner")).blockIndex
        for (text, expected) in [("OUTER_BEFORE", outer), ("INNER_NOTE", inner),
                                 ("INNER_CONTINUATION", inner), ("OUTER_AFTER", outer)] {
            let range = original.range(of: text)
            XCTAssertEqual(document.sourceIndex.block(containing: range), expected, text)
            XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), text)
        }
        let target = try XCTUnwrap(document.navigationIndex.anchorTarget("fnref-inner-2"))
        XCTAssertEqual(target.blockIndex, outer)
        let visible = MarkdownSelectionText.copy(try XCTUnwrap(MarkdownSelectionText.fullSelection(in: document)), from: document)
        for text in ["OUTER_BEFORE", "INNER_NOTE", "INNER_CONTINUATION", "OUTER_AFTER", "END_BODY"] {
            XCTAssertEqual(visible.components(separatedBy: text).count, 2, text)
        }
    }

    func testFootnoteTabsAndEmptyOrUnclosedDefinitionsKeepLiteralContent() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "Read[^tab], [^outer], [^inner], [^empty], [^fence].", "",
                "- [^tab]: TAB_NOTE", "\t  TAB_CONTINUATION", "",
                "[^outer]: [^inner]: INLINE_NESTED_NOTE", "",
                "[^empty]:", "",
                "[^fence]:", "    ```text", "    FENCED_CONTENT", "    ", "    "
            ].joined(separator: ending) + ending
            let document = try await MarkdownDocument.parse(source)
            for name in ["tab", "outer", "inner", "empty", "fence"] {
                XCTAssertNotNil(document.navigationIndex.anchorTarget("fn-\(name)"), name)
            }
            let original = source as NSString
            for (name, text) in [
                ("tab", "TAB_NOTE"), ("tab", "TAB_CONTINUATION"),
                ("inner", "INLINE_NESTED_NOTE"), ("fence", "FENCED_CONTENT")
            ] {
                let target = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-\(name)"))
                let range = original.range(of: text)
                XCTAssertEqual(document.sourceIndex.block(containing: range), target.blockIndex)
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), text)
            }
            let target = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-fence"))
            guard case .list(_, _, let items) = document.blocks[target.blockIndex].content,
                  case .code(let code, _, _)? = items.first?.blocks.first else {
                return XCTFail("Expected the native fenced code block")
            }
            XCTAssertEqual(code, "FENCED_CONTENT\n\n\n")
        }
    }

    func testInlineLinkSuffixesAndHardBreaksAdvanceOriginalCoordinates() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "[reference][multi", "line] AFTER_REFERENCE [ordinary](next.md)",
                "[inline](", "destination.md", "\"title\") AFTER_INLINE",
                "![picture][image", "label] AFTER_IMAGE",
                "Hard break\\", "AFTER_BREAK [final](final.md)",
                "", "[multi line]: guide.md", "[image label]: img.png"
            ].joined(separator: ending)
            let document = try await MarkdownDocument.parse(source)
            let original = source as NSString
            let nodes = document.blocks.flatMap { block -> [MarkdownInline] in
                if case let .paragraph(inlines) = block.content { return inlines }
                return []
            }
            for (raw, destination) in [
                ("[reference][multi" + ending + "line]", "guide.md"),
                ("[ordinary](next.md)", "next.md"),
                ("[inline](" + ending + "destination.md" + ending + "\"title\")", "destination.md"),
                ("[final](final.md)", "final.md")
            ] {
                let expected = original.range(of: raw)
                XCTAssertTrue(nodes.contains { node in
                    guard case let .link(url, _, range) = node else { return false }
                    return url == destination && range == expected
                }, raw)
            }
            XCTAssertTrue(nodes.contains { node in
                guard case let .image(url, _, range) = node else { return false }
                return url == "img.png" && range == original.range(of: "![picture][image" + ending + "label]")
            })
            for text in ["AFTER_REFERENCE", "AFTER_INLINE", "AFTER_IMAGE", "AFTER_BREAK"] {
                XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: text), from: document), text)
            }
        }
    }

    func testReferenceDefinitionsAndContainerPrefixesKeepPhysicalInlinePositions() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let source = [
                "[root]: root.md", "  ROOT_VISIBLE [root]", "ROOT_CONTINUATION", "",
                "> [quote]: quote.md", ">  QUOTE_VISIBLE [quote]", "QUOTE_LAZY", "",
                "- [item]: item.md", "   ITEM_VISIBLE [item]", "ITEM_LAZY", "",
                "[section]: section.md", "Heading [section]", "---", "",
                "Read[^note].", "",
                "[^note]: [local]: local.md", "    NOTE_VISIBLE [local]"
            ].joined(separator: ending)
            let original = source as NSString
            let document = try await MarkdownDocument.parse(source)
            for text in ["ROOT_VISIBLE", "ROOT_CONTINUATION", "QUOTE_VISIBLE", "QUOTE_LAZY",
                         "ITEM_VISIBLE", "ITEM_LAZY", "Heading", "NOTE_VISIBLE"] {
                let range = original.range(of: text)
                XCTAssertNotNil(document.sourceIndex.block(containing: range), text)
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), text, text)
            }
            let heading = try XCTUnwrap(document.headingOutline.first)
            XCTAssertEqual(heading.identity.offset, original.range(of: "Heading").location)
            let note = try XCTUnwrap(document.navigationIndex.anchorTarget("fn-note"))
            XCTAssertEqual(document.sourceIndex.block(containing: original.range(of: "NOTE_VISIBLE")),
                           note.blockIndex)
        }
    }

    func testFootnoteProjectionsShareNativeReferenceExpansionBudget() async throws {
        let destination = String(repeating: "x", count: 40_000) + ".md"
        for (first, second) in [("first", "second"), ("second", "first")] {
            let source = """
                Body [body][shared] and [^\(first)] [^\(second)].

                [^first]: Note [first][shared] $x$.

                [^second]: Note [second][shared] $y$.

                [shared]: \(destination)
                """
            let original = source as NSString
            // The native minimum 100KB reference expansion budget permits two
            // 40KB targets in citation order, even with another AST pass.
            for _ in 0..<4 {
                let document = try await MarkdownDocument.parse(source)
                XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "[body][shared]"), from: document), "body")
                XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "[\(first)][shared]"), from: document), first)
                XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: "[\(second)][shared]"), from: document),
                               "[\(second)][shared]")
                XCTAssertNotNil(document.navigationIndex.anchorTarget("fn-first"))
                XCTAssertNotNil(document.navigationIndex.anchorTarget("fn-second"))
            }
        }
    }

    func testFootnoteReferencesShareDocumentWideLinkDefinitions() async throws {
        let source = [
            "\u{FEFF}---", "name: References", "---", "",
            "[Body][inside], [Duplicate][dup], note[^note].", "",
            "[^note]:",
            "    [inside]: docs/inside.md",
            "    [dup]: first.md",
            "",
            "    Note [**Shared**][shared], [Shortcut], ![alt][pic], [multiline][multi",
            "    line], [escaped][a\\]b], [Straße], [missing].",
            "",
            "[dup]: later.md",
            "[shared]: <docs/guide with space.md> \"title\"",
            "[Shortcut]: shortcut.md",
            "[pic]: img.png",
            "[multi line]: multi.md",
            "[a\\]b]: escaped.md",
            "[STRASSE]: unicode.md"
        ].joined(separator: "\r\n")
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let bodyOffset = original.range(of: "[Body][inside]").location
        let bodyIndex = try XCTUnwrap(document.sourceIndex.block(atUTF16Offset: bodyOffset))
        guard case let .paragraph(bodyNodes) = document.blocks[bodyIndex].content else {
            return XCTFail("Expected body paragraph")
        }
        let definition = try XCTUnwrap(document.blocks.first { $0.anchor == "fn-note" })
        guard case let .list(_, _, items) = definition.content,
              let item = items.first else { return XCTFail("Expected note list") }
        let noteNodes = item.blocks.flatMap { block -> [MarkdownInline] in
            if case let .paragraph(nodes) = block { return nodes }
            return []
        }
        let expected = [
            ("[Body][inside]", "docs/inside.md"),
            ("[Duplicate][dup]", "first.md"),
            ("[**Shared**][shared]", "docs/guide with space.md"),
            ("[Shortcut]", "shortcut.md"),
            ("[multiline][multi\r\n    line]", "multi.md"),
            ("[escaped][a\\]b]", "escaped.md"),
            ("[Straße]", "unicode.md")
        ]
        let links = (bodyNodes + noteNodes).compactMap { node -> (String, NSRange)? in
            if case let .link(destination, _, source) = node, let source {
                return (destination, source)
            }
            return nil
        }
        for (raw, destination) in expected {
            let range = original.range(of: raw)
            XCTAssertTrue(links.contains { $0.0 == destination && $0.1 == range }, raw)
        }
        XCTAssertTrue(noteNodes.contains {
            if case let .image(destination, alt, range) = $0 {
                return destination == "img.png" && alt == "alt" && range == original.range(of: "![alt][pic]")
            }
            return false
        })
        for (raw, visible) in [("[Body][inside]", "Body"), ("[**Shared**][shared]", "Shared"),
                               ("[Shortcut]", "Shortcut"), ("[missing]", "[missing]")] {
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: raw), from: document), visible)
        }
    }

    func testFootnoteDefinitionsProjectAllBlocksAndOriginalCoordinates() async throws {
        let source = [
            "\u{FEFF}---", "name: 中文 🧪", "---", "",
            "Read[^rich].", "",
            "[^rich]: First **bold**.",
            "",
            "    Second [label](other.md) and $x_i$.",
            "",
            "    - List item",
            "      - Nested item",
            "",
            "    ```swift",
            "    let value = 42",
            "    ```",
            "",
            "    > Quoted text",
            "",
            "    <div>HTML &amp; 中文</div>",
            "",
            "TRAILING_BODY"
        ].joined(separator: "\r\n")
        let document = try await MarkdownDocument.parse(source)
        let original = source as NSString
        let definition = try XCTUnwrap(document.blocks.first { $0.anchor == "fn-rich" })
        let whole = try XCTUnwrap(definition.sourceRange)
        XCTAssertEqual(original.substring(with: whole),
                       String(source[source.range(of: "[^rich]:")!.lowerBound..<source.range(of: "\r\n\r\nTRAILING_BODY")!.lowerBound]))
        XCTAssertTrue(String(describing: definition.content).contains("strong"))
        XCTAssertTrue(String(describing: definition.content).contains("list"))
        XCTAssertTrue(String(describing: definition.content).contains("code"))
        XCTAssertTrue(String(describing: definition.content).contains("quote"))
        XCTAssertTrue(String(describing: definition.content).contains("html"))
        for (raw, visible) in [
            ("bold", "bold"), ("Second", "Second"), ("label", "label"),
            ("$x_i$", "x_i"), ("Nested item", "Nested item"),
            ("let value = 42", "let value = 42"), ("Quoted text", "Quoted text"),
            ("&amp;", "&"), ("TRAILING_BODY", "TRAILING_BODY")
        ] {
            XCTAssertEqual(MarkdownSelectionText.copy(original.range(of: raw), from: document), visible, raw)
        }
        let body = document.blocks.filter { $0.anchor != "fn-rich" }
        XCTAssertFalse(body.contains { String(describing: $0.content).contains("Nested item") },
                       "Continuation blocks belong only to their definition")
    }

    func testFootnotesRespectCodeFencesAndUnresolvedReferences() async throws {
        let source = """
            Text has unresolved[^missing] reference and escaped \\[^escaped].

            ```markdown
            [^hidden]: Do not index me.
            ```

            [^visible]: A visible note.

            Text references[^visible].
            """
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.blocks.filter { $0.anchor?.hasPrefix("fn-") == true }.count, 1)
        XCTAssertTrue(document.blocks.contains { $0.anchor == "fn-visible" })
        XCTAssertFalse(document.blocks.contains { $0.anchor == "fn-hidden" })
        XCTAssertTrue(String(describing: document.blocks.first?.content).contains("[^missing]"))
    }

    func testLargeDocumentParsesOffMainActorAndKeepsEnd() async throws {
        for lines in [500, 5_000, 20_000] {
            let source = (0..<lines).map { "Paragraph \($0) **inline**" }.joined(separator: "\n\n")
            let clock = ContinuousClock()
            let start = clock.now
            let document = try await MarkdownDocument.parse(source)
            let elapsed = start.duration(to: clock.now)
            XCTAssertEqual(document.blocks.count, lines)
            guard case let .paragraph(last) = document.blocks.last?.content else {
                return XCTFail("Missing final paragraph")
            }
            XCTAssertTrue(String(describing: last).contains("\(lines - 1)"))
            print("SwiftMarkdown AST \(lines) paragraphs: \(elapsed)")
        }
    }

    private func containsImageOrDetails(_ nodes: [MarkdownHTML]) -> Bool {
        nodes.contains { node in
            switch node {
            case .image, .details: true
            case .paragraph(let children), .quote(let children): containsImageOrDetails(children)
            default: false
            }
        }
    }

    private func describe(_ block: MarkdownDocument.Block) -> String {
        switch block.content {
        case .rawHTML(let text, _): text
        case .html(let nodes): String(describing: nodes)
        case .paragraph(let inline), .heading(_, let inline, _): String(describing: inline)
        default: String(describing: block.content)
        }
    }
}

import Accessibility
import AppKit
import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@MainActor
final class MarkdownPreviewUITests: XCTestCase {
    private func markdownHeading(_ anchor: String, in preview: XCUIElement) -> XCUIElement {
        preview.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.\(anchor)").firstMatch
    }

    func testFrontMatterTablePrecedesBodyWithoutMetadataMenu() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            ---
            title: Metadata preview 中文
            details:
              enabled: false
              languages:
                - Swift
                - 中文
            ---
            # Body

            Unchanged source.
            """
        let file = try fixture.file("FrontMatter.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        XCTAssertTrue(app.menuItems["Outline…"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.menuItems["Front Matter…"].exists)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        for value in ["title", "Metadata preview 中文", "details", "enabled", "false", "languages", "Swift", "中文"] {
            let text = preview.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ OR value == %@", value, value)).firstMatch
            XCTAssertTrue(text.waitForExistence(timeout: 10), "Missing native metadata value: \(value)")
        }
        let title = preview.staticTexts["Metadata preview 中文"].firstMatch
        let body = markdownHeading("body", in: preview)
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertLessThan(title.frame.minY, body.frame.minY)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testThousandCharacterMarkdownTablesWrapInsideTheReader() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let values = [String(repeating: "UNBROKEN", count: 140), String(repeating: "中文🛰️", count: 520)]
        let sources = [
            "| Latin | CJK |\n| --- | --- |\n| \(values[0]) | \(values[1]) |",
            "<table><tr><th>Latin</th><th>CJK</th></tr><tr><td>\(values[0])</td><td>\(values[1])</td></tr></table>"
        ]
        let files = try sources.enumerated().map { try fixture.file("LongTable\($0.offset).md", text: $0.element) }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        for (index, file) in files.enumerated() {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
            app.typeKey("v", modifierFlags: [.command, .shift])
            let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
            XCTAssertTrue(preview.waitForExistence(timeout: 15))
            for value in values {
                let text = preview.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", value, value)).firstMatch
                XCTAssertTrue(text.waitForExistence(timeout: 10))
                let wrapped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    text.frame.height > 30 && text.frame.width <= preview.frame.width
                        && text.frame.maxX <= preview.frame.maxX + 1
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [wrapped], timeout: 10), .completed)
            }
            XCTAssertEqual(try Data(contentsOf: file), Data(sources[index].utf8))
        }
    }

    func testGitHubAlertsShowFiveNativeTitlesAndPreserveQuotedContent() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let titles = ["Note", "Tip", "Important", "Warning", "Caution"]
        let source = titles.enumerated().map { index, title in
            "> [!\(title.uppercased())]\n> Body \(index + 1) 中文"
        }.joined(separator: "\n\n")
        let file = try fixture.file("Alerts.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        for (index, title) in titles.enumerated() {
            let header = preview.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ OR value == %@", title, title
            )).firstMatch
            XCTAssertTrue(header.waitForExistence(timeout: 10), "Missing native \(title) title")
            let body = preview.staticTexts["Body \(index + 1) 中文"].firstMatch
            XCTAssertTrue(body.waitForExistence(timeout: 5), "Missing quoted body for \(title)")
        }
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testRealBaileyDocumentationPreviewKeepsItsOriginalBytes() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = repository.appendingPathComponent("docs/testing.md")
        let original = try Data(contentsOf: sourceURL)
        let source = try XCTUnwrap(String(data: original, encoding: .utf8))
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = fixture.root.appendingPathComponent("Actual-Testing.md")
        try FileManager.default.copyItem(at: sourceURL, to: file)

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual((editor.value as? String)?.count, source.count)
        XCTAssertTrue((editor.value as? String)?.hasPrefix("# 测试与验收") == true,
                      "Opening the source must preserve the original heading delimiter")

        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        XCTAssertTrue(preview.descendants(matching: .any).matching(
            identifier: "bailey.markdown.heading.测试与验收").firstMatch.waitForExistence(timeout: 15),
                      "The real repository document must render its first heading")
        XCTAssertTrue(preview.staticTexts["完成标准"].waitForExistence(timeout: 15))
        preview.swipeUp()
        XCTAssertTrue(preview.exists, "Long real documentation must remain readable after scrolling")

        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual((editor.value as? String)?.count, source.count)
        XCTAssertEqual(try Data(contentsOf: file), original,
                       "Opening, scrolling, and closing preview must not write the source file")
    }

    func testGFMTaskMarkersAreReadOnlyAndLineBreaksKeepTheirReadingSemantics() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # GFM interaction

            Soft first
            soft second

            Hard first\\
            hard second

            > - [x] Completed fixture task
            >   - Nested action with **emphasis** and العربية
            > - [ ] Pending fixture task
            """
        let file = try fixture.file("GFM.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        app.typeKey("v", modifierFlags: [.command, .shift])

        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        func text(containing value: String) -> XCUIElement {
            preview.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                                     value, value)).firstMatch
        }
        XCTAssertTrue(text(containing: "Soft first soft second").waitForExistence(timeout: 10))
        XCTAssertTrue(text(containing: "Hard first\nhard second").exists)
        XCTAssertTrue(text(containing: "Nested action with emphasis and العربية").exists)
        for state in ["Completed", "Incomplete"] {
            let marker = preview.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ OR value == %@", state, state
            )).firstMatch
            guard marker.waitForExistence(timeout: 5) else {
                return XCTFail("Missing task state \(state) in the native AX tree: \(preview.debugDescription)")
            }
            marker.click()
            XCTAssertTrue(marker.exists, "A read-only marker must keep its original state")
        }
        XCTAssertEqual(preview.checkBoxes.count, 0, "A task marker must not expose a toggle action")
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source, "Task marks must not edit the TextKit buffer")
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testInlineAndBlockHTMLLinksUseHandPointerWithoutWebKit() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let destination = try fixture.file("docs/guide.md", text: "# Actual guide")
        let source = try fixture.file("HTMLLinks.md", text: """
            # Native HTML links

            Before <a href="docs/guide.md"><strong>Inline HTML</strong></a> after.

            <p><a href="docs/guide.md"><em>Block HTML</em></a></p>
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        for label in ["Inline HTML", "Block HTML"] {
            let link = preview.links[label]
            XCTAssertTrue(link.waitForExistence(timeout: 10), preview.debugDescription)
            link.hover()
            XCTAssertEqual(NSCursor.currentSystem?.hotSpot, NSCursor.pointingHand.hotSpot,
                           "HTML \(label) must use the pointing-hand cursor over actual linked text")
            link.click()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(destination, in: window)
                .waitForExistence(timeout: 10), "\(label) did not open the authorized project file")
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(preview.waitForExistence(timeout: 10))
        }
    }

    func testHoverUsesHandOnlyForActualMarkdownLinks() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Pointer.md", text: """
            # Plain Heading

            Regular text has a text-selection cursor.

            [Read guide](guide.md) and [More info](https://example.invalid/docs?q=one#part) after.
            """)
        let destination = try fixture.file("guide.md", text: "# Guide")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let heading = preview.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.plain-heading").firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        heading.hover()
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        XCTAssertFalse(status.exists, "A normal reader has no permanent status bar")
        let viewportBefore = preview.frame
        guard let normal = NSCursor.currentSystem else { return XCTFail("System cursor unavailable") }
        let hand = NSCursor.pointingHand
        XCTAssertFalse(normal.image.tiffRepresentation == hand.image.tiffRepresentation
                       && normal.hotSpot == hand.hotSpot,
                       "Ordinary Markdown text must not inherit the hand cursor")

        let link = preview.links["Read guide"]
        XCTAssertTrue(link.waitForExistence(timeout: 10), preview.debugDescription)
        link.hover()
        guard let cursor = NSCursor.currentSystem else { return XCTFail("Link cursor unavailable") }
        XCTAssertEqual(cursor.hotSpot, hand.hotSpot,
                       "A link must expose the pointing-hand system cursor")
        XCTAssertEqual(cursor.image.tiffRepresentation, hand.image.tiffRepresentation,
                       "Moving onto a Markdown text link must change the actual cursor shape")
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.value as? String ?? status.label, "guide.md")
        XCTAssertEqual(preview.frame, viewportBefore, "Hover must not resize the document viewport")
        XCTAssertLessThanOrEqual(abs(preview.frame.maxY - status.frame.maxY), 22)
        let second = preview.links["More info"]
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        second.hover()
        XCTAssertEqual(NSCursor.currentSystem?.hotSpot, hand.hotSpot,
                       "Another link in the same paragraph must also use the hand pointer")
        let next = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            status.exists && (status.value as? String ?? status.label) == "https://example.invalid/docs?q=one#part"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [next], timeout: 5), .completed)
        XCTAssertEqual(preview.frame, viewportBefore)
        let plain = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "Regular text has a text-selection cursor"
        )).firstMatch
        XCTAssertTrue(plain.waitForExistence(timeout: 10))
        plain.hover()
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertNotEqual(NSCursor.currentSystem?.hotSpot, hand.hotSpot,
                          "Leaving a link must restore the normal text cursor")
        guard let textPointer = NSCursor.currentSystem else {
            return XCTFail("Selectable prose must expose a system cursor")
        }
        XCTAssertGreaterThan(textPointer.image.size.height, textPointer.image.size.width * 1.5,
                             "Selectable Markdown prose must restore the tall I-beam pointer")
        let anchor = preview.buttons.matching(identifier: "bailey.markdown.anchor.plain-heading").firstMatch
        XCTAssertTrue(anchor.waitForExistence(timeout: 10))
        for iteration in 0..<10 {
            anchor.hover()
            let handReady = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in NSCursor.currentSystem?.hotSpot == hand.hotSpot },
                object: nil
            )
            let handSettled = XCTWaiter.wait(for: [handReady], timeout: 2) == .completed
            if !handSettled {
                print("ANCHOR_HOVER_FAILURE iteration=\(iteration) mouse=\(NSEvent.mouseLocation) anchor=\(anchor.frame) cursor=\(String(describing: NSCursor.currentSystem?.hotSpot))")
            }
            XCTAssertTrue(handSettled,
                          "The heading button must settle to the native hand cursor after each hover")
            plain.hover()
            let textReady = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in NSCursor.currentSystem?.hotSpot != hand.hotSpot },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [textReady], timeout: 2), .completed,
                           "Leaving a heading link must restore the text-selection cursor")
        }
        link.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(destination, in: window).waitForExistence(timeout: 10),
                      "Link cursor tracking must not steal the native Text click action")
    }

    func testFootnoteLinkOpensSeparatedNumberedSection() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let filler = (0..<40).map { "Paragraph \($0) with safe content." }
            .joined(separator: "\n\n")
        let file = try fixture.file("Footnotes.md", text: """
            # Footnote article

            Read the attached footnote[^ref].

            \(filler)

            [^ref]: A separate, **formatted** native footnote.
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let reference = preview.links["1"].firstMatch
        XCTAssertTrue(reference.waitForExistence(timeout: 15), preview.debugDescription)
        reference.hover()
        let original = XCTAttachment(screenshot: window.screenshot())
        original.name = "GitHub superscript footnote link"
        original.lifetime = .keepAlways
        add(original)

        reference.click()
        let reached = XCTAttachment(screenshot: window.screenshot())
        reached.name = "GitHub footnote section immediately after navigation"
        reached.lifetime = .keepAlways
        add(reached)
        let definition = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "A separate, formatted native footnote"
        )).firstMatch
        XCTAssertTrue(definition.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertTrue(preview.frame.intersects(definition.frame),
                      "Clicking a footnote reference must reveal the separated note")
    }

    func testRepeatedHeadingFootnoteAndInvalidCrossFileFragments() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let filler = (0..<48).map { "Paragraph \($0) before the second heading." }
            .joined(separator: "\n\n")
        let targetSource = [
            "# Target document", "", "## Duplicate", "",
            filler, "", "## Duplicate", "", "Footnote reference[^ref].", "",
            "[^ref]: Destination note **with emphasis**."
        ].joined(separator: "\n")
        let target = try fixture.file("Notes.md", text: targetSource)
        let index = try fixture.file("Index.md", text: [
            "# Index", "",
            "[Second repeated heading](Notes.md#duplicate-1)", "",
            "[Linked footnote](Notes.md#fn-ref)", "",
            "[Invalid fragment](Notes.md#heading-does-not-exist)"
        ].joined(separator: "\n"))
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let indexTab = WorkspaceUITestSupport.fileTab(index, in: window)
        let targetTab = WorkspaceUITestSupport.fileTab(target, in: window)
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))

        let repeated = preview.links["Second repeated heading"]
        XCTAssertTrue(repeated.waitForExistence(timeout: 10))
        repeated.click()
        XCTAssertTrue(targetTab.waitForExistence(timeout: 15))
        let secondAnchor = WorkspaceUITestSupport.element(
            "bailey.markdown.anchor.duplicate-1", in: app
        )
        XCTAssertTrue(secondAnchor.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(secondAnchor.frame.intersection(window.frame).height, 1,
                             "The duplicate suffix must select the second heading, not the first")

        indexTab.click()
        let footnote = preview.links["Linked footnote"]
        XCTAssertTrue(footnote.waitForExistence(timeout: 10))
        footnote.click()
        let note = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "Destination note with emphasis"
        )).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(note.frame.intersection(window.frame).height, 1,
                             "A cross-file footnote fragment must reach its definition")

        indexTab.click()
        let invalid = preview.links["Invalid fragment"]
        XCTAssertTrue(invalid.waitForExistence(timeout: 10))
        invalid.click()
        let warning = app.staticTexts["Could not open this link."].firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(warning.frame.intersection(window.frame).height, 1,
                             "An invalid cross-file fragment must show an immediately visible error")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), targetSource)
    }

    func testFootnoteReferenceLinkOpensActualCrossFileHeading() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let destinationText = "# Guide\n\n" + (0..<60).map { "Paragraph \($0)." }
            .joined(separator: "\n\n") + "\n\n## Reached section\n\nUnmodified target."
        let destination = try fixture.file("Guide 中文.md", text: destinationText)
        let source = [
            "# Index", "", "Read the note[^note].", "",
            "[^note]: Open [the guide][guide", "    label].", "",
            "[guide label]: <Guide 中文.md#reached-section>"
        ].joined(separator: "\r\n")
        let index = try fixture.file("Index.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let note = preview.links["1"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        note.click()
        let link = preview.links["the guide"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(destination, in: window).waitForExistence(timeout: 15))
        let heading = markdownHeading("reached-section", in: preview)
        XCTAssertTrue(heading.waitForExistence(timeout: 20))
        XCTAssertGreaterThan(heading.frame.intersection(window.frame).height, 1)
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), source)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), destinationText)
    }

    func testRelativeMarkdownUnicodeFileFragmentOpensItsTargetHeading() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let destinationText = "# Document\n\n" + (0..<70).map { index in
            "Paragraph \(index): 中英 mixed content."
        }.joined(separator: "\n\n") + "\n\n## 章节 中文\n\nReached target."
        let original = "# Previously opened source\n"
        let destination = try fixture.file("Notes 中文.md", text: original)
        let index = try fixture.file("Index.md", text: [
            "# Index", "",
            "[Open Chinese chapter](Notes%20%E4%B8%AD%E6%96%87.md#%E7%AB%A0%E8%8A%82-%E4%B8%AD%E6%96%87)"
        ].joined(separator: "\n"))
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let previous = WorkspaceUITestSupport.fileRow(destination, in: window)
        XCTAssertTrue(previous.waitForExistence(timeout: 15))
        previous.doubleClick()
        let oldBytesLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.firstMatch.value as? String == original
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [oldBytesLoaded], timeout: 10), .completed)
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        try Data(destinationText.utf8).write(to: destination, options: .atomic)
        let link = preview.links["Open Chinese chapter"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.click()
        let targetTab = WorkspaceUITestSupport.fileTab(destination, in: window)
        XCTAssertTrue(targetTab.waitForExistence(timeout: 15),
                      "Relative links must reuse the real authorized destination FileTab")
        XCTAssertTrue(preview.waitForExistence(timeout: 20),
                      "A target link with a heading fragment must open native Markdown preview")
        let heading = markdownHeading("章节-中文", in: preview)
        XCTAssertTrue(heading.waitForExistence(timeout: 20))
        XCTAssertGreaterThan(heading.frame.intersection(preview.frame).height, 1,
                             "The cross-file fragment must reach a heading only present in the reloaded document")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file")
            .matching(NSPredicate(format: "value == %@", destination.standardizedFileURL.path)).count, 1)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), destinationText)
    }

    func testPercentEncodedChineseHeadingAndMissingFragmentNavigateNatively() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let filler = (0..<65).map { "Long paragraph \($0) of Markdown content." }
            .joined(separator: "\n\n")
        let file = try fixture.file("Chinese-Anchor.md", text: [
            "# Navigation", "",
            "[Jump Chinese](#章节-中文) and [Missing](#no-such-heading).", "",
            filler, "", "## 章节 中文", "", "Destination reached.", "",
            "[Missing near destination](#no-such-heading)"
        ].joined(separator: "\n"))
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))

        let missing = preview.links["Missing"]
        XCTAssertTrue(missing.waitForExistence(timeout: 10))
        missing.click()
        XCTAssertTrue(app.staticTexts["Could not open this link."].waitForExistence(timeout: 10),
                      "An unknown fragment must show an inline navigation error")

        let valid = preview.links["Jump Chinese"]
        XCTAssertTrue(valid.waitForExistence(timeout: 10))
        valid.click()
        let destination = markdownHeading("章节-中文", in: preview)
        XCTAssertTrue(destination.waitForExistence(timeout: 15),
                      "Percent-encoded Unicode fragment must resolve to its decoded heading")
        let visibleRect = destination.frame.intersection(window.frame)
        XCTAssertGreaterThan(visibleRect.height, 1,
                             "Clicking a distant Unicode heading must scroll it into the visible window")
        XCTAssertGreaterThan(visibleRect.width, 5)
        let missingAtBottom = preview.links["Missing near destination"]
        XCTAssertTrue(missingAtBottom.waitForExistence(timeout: 10))
        missingAtBottom.click()
        let warning = app.staticTexts["Could not open this link."].firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(warning.frame.intersection(window.frame).height, 1,
                             "Invalid in-page anchors must reveal their error from deep in a document")
        XCTAssertGreaterThan(missingAtBottom.frame.intersection(window.frame).height, 1,
                             "An invalid anchor must not jump the reader away from the clicked link")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8).contains("## 章节 中文"), true)
    }

    func testCustomFragmentRevealsNestedDisclosureAndExactHeading() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let filler = (0..<40).map { "Paragraph \($0) before the target." }
            .joined(separator: "\n\n")
        let file = try fixture.file("Nested-Anchors.md", text: """
            # Navigation

            [Go to custom](#custom-target)

            \(filler)

            <details>
            <summary>Outer</summary>

            <details>
            <summary>Inner</summary>

            <a name="custom-target"></a>

            ## Hidden heading

            Target paragraph.

            [Return to top](#navigation)

            </details>

            </details>
            """)
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let link = preview.links["Go to custom"]
        XCTAssertTrue(link.waitForExistence(timeout: 15))
        link.click()
        let heading = markdownHeading("hidden-heading", in: preview)
        XCTAssertTrue(heading.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertGreaterThan(heading.frame.intersection(preview.frame).height, 1)
        let back = preview.links["Return to top"]
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.click()
        XCTAssertTrue(markdownHeading("navigation", in: preview).waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testHeadingLinkScrollsToAnchorAndProvidesCopyablePointerTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let filler = (0..<45).map { "Paragraph \($0) before the target." }
            .joined(separator: "\n\n")
        let file = try fixture.file("Anchors.md", text: """
            # Navigation

            [Go to details](#detail-section)

            \(filler)

            ## Detail Section

            Target paragraph is visible after navigation.

            [Return to top](#navigation)
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let link = preview.links["Go to details"]
        XCTAssertTrue(link.waitForExistence(timeout: 15), preview.debugDescription)
        link.click()

        let heading = markdownHeading("detail-section", in: preview)
        XCTAssertTrue(heading.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertTrue(preview.frame.intersects(heading.frame),
                      "Anchor navigation must scroll the destination into the visible viewport")
        heading.hover()
        let hovered = XCTAttachment(screenshot: window.screenshot())
        hovered.name = "GitHub heading link hovered after in-document navigation"
        hovered.lifetime = .keepAlways
        add(hovered)
        let copy = preview.buttons.matching(
            identifier: "bailey.markdown.anchor.detail-section"
        ).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 10), preview.debugDescription)
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "#detail-section")
        let back = preview.links["Return to top"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), preview.debugDescription)
        back.hover()
        XCTAssertEqual(NSCursor.currentSystem?.hotSpot, NSCursor.pointingHand.hotSpot,
                       "A link revealed after scrolling must use the hand cursor")
        back.click()
        let start = markdownHeading("navigation", in: preview)
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertTrue(preview.frame.intersects(start.frame),
                      "In-document navigation must restore the heading at the top")
    }

    func testStyledMarkdownLinkRetainsRichTextAndOpensTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let destination = try fixture.file("docs/guide.md", text: "# Target\n\nDestination body.")
        let source = try fixture.file("Links.md", text: """
            # Styled links

            [**Bold** *Italic* ~~Strike~~](docs/guide.md)
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let link = preview.links["Bold Italic Strike"]
        XCTAssertTrue(link.waitForExistence(timeout: 15), preview.debugDescription)
        link.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(destination, in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(preview.staticTexts["Target"].waitForExistence(timeout: 10),
                      "A normal rendered link opens the other Markdown file in Preview")
        XCTAssertTrue(preview.staticTexts["Destination body."].exists)
        XCTAssertFalse(window.textViews.firstMatch.exists)
    }

    func testSplitMarkdownSourceAndReaderChooseDifferentDestinationSurfaces() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "[Open guide](Guide.md)\n"
        let guide = "# Rendered guide\n\nA destination paragraph.\n"
        let index = try fixture.file("Index.md", text: source)
        let destination = try fixture.file("Guide.md", text: guide)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        let link = window.links["Open guide"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)

        let reader = window.descendants(matching: .any).matching(identifier: "bailey.markdown.preview").firstMatch
        let sourceViewport = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        XCTAssertTrue(sourceViewport.exists)
        // The native text scroll view excludes the editor's line-number gutter.
        let leading = try XCTUnwrap(window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.map { $0.frame.midX }
            .filter { $0 < sourceViewport.frame.minX }.max())
        let sourcePane = CGRect(x: leading, y: sourceViewport.frame.minY,
                                width: reader.frame.minX - leading, height: sourceViewport.frame.height)
        let statuses = window.staticTexts.matching(identifier: "bailey.linkHoverStatus")
        link.hover()
        XCTAssertTrue(statuses.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses.firstMatch.value as? String ?? statuses.firstMatch.label, "Guide.md")
        XCTAssertTrue(reader.frame.insetBy(dx: -2, dy: -2).contains(statuses.firstMatch.frame))
        let point = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: 20, dy: 7))
        XCUIElement.perform(withKeyModifiers: .command) {
            point.hover()
            let sourceStatus = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                statuses.count == 1 && sourcePane.insetBy(dx: -2, dy: -2).contains(statuses.firstMatch.frame)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [sourceStatus], timeout: 5), .completed, window.debugDescription)
            XCTAssertEqual(statuses.firstMatch.value as? String ?? statuses.firstMatch.label, "Guide.md")
            point.click()
        }
        XCTAssertTrue(statuses.firstMatch.waitForNonExistence(timeout: 5))
        let guideTab = WorkspaceUITestSupport.fileTab(destination, in: window)
        XCTAssertTrue(guideTab.waitForExistence(timeout: 10))
        let inSource = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == guide
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [inSource], timeout: 10), .completed)
        XCTAssertTrue(link.exists, "The Index preview remains visible in its own split")

        link.click()
        XCTAssertTrue(window.staticTexts["Rendered guide"].waitForExistence(timeout: 10))
        XCTAssertTrue(window.staticTexts["A destination paragraph."].exists)
        XCTAssertFalse(editor.exists)
        XCTAssertTrue(link.exists, "The original preview still remains in its own split")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file")
            .matching(NSPredicate(format: "value == %@", destination.standardizedFileURL.path)).count, 1)
        XCTAssertEqual(try Data(contentsOf: index), Data(source.utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data(guide.utf8))
    }

    func testReaderLinkToExistingCompanionKeepsOtherPaneAndMakesGuideActive() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let guide = try fixture.file("Guide.md", text: "# Guide companion\n")
        let index = try fixture.file("Index.md", text: "# Index remains visible\n\n[Open guide](Guide.md)\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let guideRow = WorkspaceUITestSupport.fileRow(guide, in: window)
        XCTAssertTrue(guideRow.waitForExistence(timeout: 15))
        guideRow.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        let guideHeading = window.staticTexts["Guide companion"]
        XCTAssertTrue(guideHeading.waitForExistence(timeout: 10))

        let indexRow = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(indexRow.waitForExistence(timeout: 10))
        indexRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(index, in: window).waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let link = window.links["Open guide"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        XCTAssertTrue(guideHeading.exists)
        link.click()
        XCTAssertTrue(window.staticTexts["Index remains visible"].exists)
        XCTAssertTrue(guideHeading.exists)
        XCTAssertFalse(editor.exists, "Opening an existing companion cannot switch the other pane to its source")
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 10))
        let readers = window.scrollViews.matching(identifier: "bailey.markdown.preview").allElementsBoundByIndex
        let guideReader = try XCTUnwrap(readers.first(where: {
            $0.frame.contains(CGPoint(x: guideHeading.frame.midX, y: guideHeading.frame.midY))
        }))
        XCTAssertTrue(guideReader.frame.contains(CGPoint(x: query.frame.midX, y: query.frame.midY)),
                      "The Find shortcut must belong to the active guide companion, not the Index pane")
    }

    func testImageBetweenParagraphWordsIsAnAccessibleNativeImage() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("tiny.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24">
              <circle cx="12" cy="12" r="10" fill="#1479ca"/>
            </svg>
            """)
        let file = try fixture.file("Mixed.md", text: "# Mixed content\n\nBefore ![tiny](tiny.svg) after.\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        XCTAssertEqual(app.state, .runningForeground,
                       "The GUI test must own the graphical session before opening the file")
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        XCTAssertTrue(preview.buttons["tiny"].waitForExistence(timeout: 15),
                      "Markdown image mixed with prose must create a native image, not only alt text: \(preview.debugDescription)")
        XCTAssertTrue(preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "Before"
        )).firstMatch.exists)
        XCTAssertTrue(preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "after"
        )).firstMatch.exists)
    }

    func testCodeFenceHighlightCopyAndFootnotesRemainNative() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let code = "let answer = 42\nprint(answer)\n"
        let file = try fixture.file("Highlight.md", text: """
            # Swift syntax

            Refer to[^note] after the code.

            ```swift
            let answer = 42
            print(answer)
            ```

            [^note]: A native footnote.
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.staticTexts["Swift syntax"].waitForExistence(timeout: 15))
        XCTAssertTrue(preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "let answer = 42"
        )).firstMatch.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertTrue(preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "A native footnote"
        )).firstMatch.waitForExistence(timeout: 15), preview.debugDescription)
        let copy = preview.buttons["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10),
                      "Copy must remain accessible to keyboard and VoiceOver before mouse hover")
        XCTAssertEqual(copy.value as? String, "Ready")
        preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "let answer = 42"
        )).firstMatch.hover()
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), code)
        XCTAssertEqual(copy.value as? String, "Copied")

        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "Swift fenced code and footnote in native Markdown"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testHTMLImageSizeIsAppliedToTheRealNativeImage() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("badge.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="320" height="120">
              <rect width="320" height="120" fill="#2980b9"/>
            </svg>
            """)
        let file = try fixture.file("Images.md", text: """
            # Sized images

            <p><img src="badge.svg" alt="Small badge" width="48" height="32"></p>

            <p><img src="badge.svg" alt="Natural badge"></p>
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let small = preview.buttons["Small badge"]
        let natural = preview.buttons["Natural badge"]
        XCTAssertTrue(small.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertTrue(natural.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertLessThanOrEqual(small.frame.width, 52, "The 48px HTML width must constrain the image")
        XCTAssertEqual(small.frame.height, 32, accuracy: 2,
                       "HTML width and height attributes should determine the displayed geometry")
        XCTAssertGreaterThan(natural.frame.width, small.frame.width * 2,
                             "An image without a width must retain the natural responsive size")
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "GitHub HTML image width in native preview"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let tab = WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let editor = app.windows.firstMatch.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let edited = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(of: "width=\"48\" height=\"32\"", with: "width=\"96\" height=\"16\"")
            + "\n\nAfter edit\n"
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(edited)
        XCTAssertEqual(editor.value as? String, edited,
                       "Source editor must never substitute typographic quotes into HTML attributes")
        XCTAssertTrue(preview.staticTexts["After edit"].waitForExistence(timeout: 10))
        XCTAssertTrue(small.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertEqual(small.frame.width, 96, accuracy: 3,
                       "Live changes to HTML dimensions must update without changing the image source")
        XCTAssertEqual(small.frame.height, 16, accuracy: 2)
    }

    func testOversizedHTMLImageScalesInsideTheNativePreview() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("badge.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="320" height="120">
              <rect width="320" height="120" fill="#2980b9"/>
            </svg>
            """)
        let file = try fixture.file("Responsive.md", text: """
            # Responsive image

            <img src="badge.svg" alt="Oversized badge" width="2000" height="800">
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let image = preview.buttons["Oversized badge"]
        XCTAssertTrue(image.waitForExistence(timeout: 15), preview.debugDescription)
        XCTAssertLessThan(image.frame.width, 1000,
                          "An oversized 2000px image must shrink inside the native Markdown viewport")
        XCTAssertLessThanOrEqual(image.frame.width, preview.frame.width,
                                 "The image must not expand beyond the visible preview width")
        XCTAssertEqual(image.frame.width / image.frame.height, 2.5, accuracy: 0.1,
                       "Responsive scaling must preserve the explicitly requested HTML aspect ratio")
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "GitHub responsive oversized image in native preview"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testAdjacentInlineHTMLStaysOnOneTextLine() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Inline.md", text: """
            # HTML inline

            <span>Alpha </span><strong>Beta</strong><span> Gamma</span>

            <details open><summary>Notes</summary><span>One </span><em>Two</em> Three</details>
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        for _ in 0..<5 {
            XCTAssertTrue(preview.staticTexts["Alpha Beta Gamma"].waitForExistence(timeout: 10),
                          "Adjacent HTML inline elements must form a single visual line")
            XCTAssertTrue(preview.staticTexts["One Two Three"].waitForExistence(timeout: 10),
                          "HTML details open must survive each preview mount")
            app.typeKey("v", modifierFlags: [.command, .shift])
            XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
            app.typeKey("v", modifierFlags: [.command, .shift])
            XCTAssertTrue(preview.waitForExistence(timeout: 10))
        }
    }

    func testMarkdownRelativeLinksOpenActualProjectFiles() throws {
        continueAfterFailure = false
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try WorkspaceUITestFixture(in: self)
        let paths = ["SECURITY.md", "AGENTS.md", "docs/testing-environment.md", "docs/features/ssh.md",
                     "docs/features/file-viewer.md", "docs/features/file-saving.md",
                     "docs/features/git.md", "docs/features/tunnels.md", "docs/signing.md"]
        var files: [String: URL] = [:]
        for path in paths {
            let original = try String(contentsOf: repository.appending(path: path), encoding: .utf8)
            files[path] = try fixture.file(path, text: original)
        }
        let security = try XCTUnwrap(files["SECURITY.md"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText("SECURITY.md")
        let result = app.buttons.matching(identifier: "bailey.commandPalette.result")
            .matching(NSPredicate(format: "value == %@", "file-" + security.path)).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10),
                      "Quick Open still opens a newly seen Markdown file in Source")
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.staticTexts["安全"].waitForExistence(timeout: 10), preview.debugDescription)
        let sourceTab = WorkspaceUITestSupport.fileTab(security, in: window)
        XCTAssertTrue(sourceTab.exists)

        for _ in 0..<2 {
            for (title, path, anchor) in [
                ("文件访问", "docs/features/file-viewer.md", "文件查看与预览路由"),
                ("文件保存", "docs/features/file-saving.md", "文件保存与数据保护"),
                ("SSH", "docs/features/ssh.md", "ssh-工作区"),
                ("AGENTS.md", "AGENTS.md", "bailey-开发规范"),
                ("docs/testing.md", "docs/testing-environment.md", "隔离环境"),
                ("Git", "docs/features/git.md", "git-仓库状态与执行环境"),
                ("隧道", "docs/features/tunnels.md", "长期-ssh-隧道"),
                ("签名", "docs/signing.md", "签名"),
            ] {
                let link = preview.links[title]
                for _ in 0..<8 {
                    if link.exists, link.frame.intersection(preview.frame).height > 12 { break }
                    preview.swipeUp()
                }
                XCTAssertTrue(link.exists && link.frame.intersection(preview.frame).height > 12,
                              "Missing visible \(title): \(preview.debugDescription)")
                link.click()
                let destination = try XCTUnwrap(files[path])
                let destinationTab = WorkspaceUITestSupport.fileTab(destination, in: window)
                XCTAssertTrue(destinationTab.waitForExistence(timeout: 10),
                              "SECURITY.md link \(title) must open \(path)")
                XCTAssertTrue(preview.waitForExistence(timeout: 15))
                let heading = markdownHeading(anchor, in: preview)
                XCTAssertTrue(heading.waitForExistence(timeout: 15),
                              "SECURITY.md link \(title) must show #\(anchor): \(preview.debugDescription)")
                XCTAssertGreaterThan(heading.frame.intersection(preview.frame).height, 1)
                XCTAssertFalse(window.textViews.firstMatch.exists)
                XCTAssertEqual(try Data(contentsOf: destination),
                               try Data(contentsOf: repository.appending(path: path)))
                destinationTab.click()
                app.typeKey("w", modifierFlags: .command)
                XCTAssertTrue(destinationTab.waitForNonExistence(timeout: 10),
                              "⌘W must close the explicitly selected \(path) tab")
                sourceTab.click()
                XCTAssertTrue(preview.waitForExistence(timeout: 10),
                              "Re-selecting SECURITY.md must restore its own preview")
                for _ in 0..<8 {
                    let heading = preview.staticTexts["安全"]
                    if heading.exists, heading.frame.intersection(preview.frame).height > 12 { break }
                    preview.swipeDown()
                }
            }
        }
    }

    func testNestedMarkdownImageInsideEmphasisUsesRealAuthorizedNativeImage() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let image = try fixture.file("nested.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="90" height="45">
              <rect width="90" height="45" fill="#2980b9"/>
            </svg>
            """)
        let source = """
            # Nested media

            **Styled prose with ![Nested chart](nested.svg) in the same paragraph.**
            """
        let document = try fixture.file("NestedImage.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(document, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let nested = preview.buttons["Nested chart"]
        XCTAssertTrue(nested.waitForExistence(timeout: 15),
                      "Image nested inside emphasis must render as interactive native media, not alt-only Text")
        XCTAssertGreaterThan(nested.frame.height, 30)
        nested.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(image, in: window).waitForExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: document, encoding: .utf8), source)
    }

    func testRealGitHubBadgeGalleryOpensActualLinkedHeading() throws {
        guard let root = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Requires the real GitHub README acceptance workspace")
        }
        let source = URL(fileURLWithPath: root).appending(path: "工作区综合验收/项目")
        let fixture = try WorkspaceUITestFixture(in: self)
        let relativeGallery = "GitHub README/徽章与统计卡"
        let gallery = fixture.root.appending(path: relativeGallery)
        try FileManager.default.createDirectory(at: gallery.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.appending(path: relativeGallery), to: gallery)
        let original = try Data(contentsOf: gallery.appending(path: "README.md"))
        let targetSource = try String(contentsOf: source.appending(path: "报告/同名.md"), encoding: .utf8)
        let target = try fixture.file("报告/同名.md", text: targetSource)
        let entry = try fixture.file("Entry.md", text: "[Open badge gallery](GitHub%20README/徽章与统计卡/README.md#确定性原生链接)")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(entry, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let entryLink = preview.links["Open badge gallery"]
        XCTAssertTrue(entryLink.waitForExistence(timeout: 10))
        entryLink.click()
        let galleryTab = WorkspaceUITestSupport.fileTab(gallery.appending(path: "README.md"), in: window)
        XCTAssertTrue(galleryTab.waitForExistence(timeout: 15))
        let badge = preview.buttons["LocalBadgeAltTarget"]
        for _ in 0..<8 {
            if badge.exists && badge.frame.intersection(preview.frame).height > 8 { break }
            preview.swipeUp()
        }
        XCTAssertTrue(badge.exists, "The real SVG badge must be an interactive element")
        XCTAssertGreaterThan(badge.frame.intersection(preview.frame).height, 8)
        badge.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(target, in: window).waitForExistence(timeout: 15))
        let anchor = WorkspaceUITestSupport.element("bailey.markdown.anchor.结论-1", in: app)
        XCTAssertTrue(anchor.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(anchor.frame.intersection(preview.frame).height, 1)
        XCTAssertEqual(try Data(contentsOf: gallery.appending(path: "README.md")), original)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), targetSource)
    }

    func testMarkdownAndHTMLImagesOpenAuthorizedFiles() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let image = try fixture.file("badge.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
              <rect width="80" height="40" fill="#2980b9"/>
            </svg>
            """)
        let document = try fixture.file("Images.md", text: """
            # Image links

            ![Markdown badge](badge.svg)

            <img src="badge.svg" alt="HTML badge" width="60" height="30">
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(document, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        for name in ["Markdown badge", "HTML badge"] {
            let button = preview.buttons[name]
            XCTAssertTrue(button.waitForExistence(timeout: 15), "Missing \(name): \(preview.debugDescription)")
            button.click()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(image, in: window).waitForExistence(timeout: 10),
                          "\(name) must open the authorized SVG file tab")
            XCTAssertTrue(WorkspaceUITestSupport.element("bailey.svg.preview", in: app).waitForExistence(timeout: 10),
                          "Non-Markdown links must retain the SVG viewer")
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(preview.waitForExistence(timeout: 10), "Must return to Markdown preview")
        }
    }

    func testSelectionAcrossSeparateMarkdownParagraphsCopiesWholeRange() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Selection.md", text: """
            # Selection

            ALPHA paragraph has original text.

            OMEGA paragraph ends the selection.
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let first = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "ALPHA paragraph"
        )).firstMatch
        let last = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "OMEGA paragraph"
        )).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10), preview.debugDescription)
        XCTAssertTrue(last.waitForExistence(timeout: 10), preview.debugDescription)
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString("Unchanged selection", forType: .string))
        let origin = first.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.2))
        let sameLine = first.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.2))
        origin.click(forDuration: 0.1, thenDragTo: sameLine)
        app.typeKey("c", modifierFlags: .command)
        let withinOne = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertNotEqual(withinOne, "Unchanged selection", "Drag gesture must first select within native Text")
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString("Unchanged selection", forType: .string))
        let target = last.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.8))
        origin.click(forDuration: 0.1, thenDragTo: target)
        app.typeKey("c", modifierFlags: .command)
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(copied.contains("paragraph has original text.") && copied.contains("OMEGA paragraph"),
                      "The native preview must support one selection across blocks; actual copied: \(copied)")
    }

    func testDragFromTrailingBodyIntoEarlierFootnoteUsesReadingOrder() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Reading order

            Reference[^note].

            [^note]: NOTE_ALPHA NOTE_OMEGA.

            ## UNSELECTED_INTERVENING_BODY

            TAIL_ALPHA TAIL_OMEGA.
            """
        let file = try fixture.file("ReadingOrder.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let tail = preview.staticTexts.containing(NSPredicate(format: "value CONTAINS %@", "TAIL_ALPHA")).firstMatch
        let note = preview.staticTexts.containing(NSPredicate(format: "value CONTAINS %@", "NOTE_ALPHA")).firstMatch
        XCTAssertTrue(tail.waitForExistence(timeout: 10), preview.debugDescription)
        XCTAssertTrue(note.waitForExistence(timeout: 10), preview.debugDescription)
        XCTAssertGreaterThan(note.frame.minY, tail.frame.minY)
        XCTAssertTrue(preview.frame.intersects(note.frame))
        let origin = tail.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        let target = note.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString("Unchanged selection", forType: .string))
        origin.click(forDuration: 0.1, thenDragTo: target)
        app.typeKey("c", modifierFlags: .command)
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(copied.contains("TAIL_OMEGA."), copied)
        XCTAssertTrue(copied.contains("NOTE_ALPHA"), copied)
        XCTAssertFalse(copied.contains("UNSELECTED_INTERVENING_BODY"), copied)
        XCTAssertLessThan(try XCTUnwrap(copied.range(of: "TAIL_OMEGA.")).lowerBound,
                          try XCTUnwrap(copied.range(of: "NOTE_ALPHA")).lowerBound)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testSecurityMarkdownSelectionCopiesOriginalText() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = try String(contentsOf: repository.appending(path: "SECURITY.md"), encoding: .utf8)
        let file = try fixture.file("SECURITY.md", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let prose = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "本页负责漏洞报告"
        )).firstMatch
        XCTAssertTrue(prose.waitForExistence(timeout: 10), preview.debugDescription)
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString("Bailey selection test", forType: .string))
        let start = prose.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.25))
        let end = prose.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.25))
        start.click(forDuration: 0.15, thenDragTo: end)
        app.typeKey("c", modifierFlags: .command)
        let copied = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        XCTAssertNotEqual(copied, "Bailey selection test", "Markdown selection must reach the native clipboard")
        XCTAssertTrue(original.contains(copied), "Copied prose must come from SECURITY.md, not a stale source")
    }

    func testHTMLHeadingListAndRelativeLinkNavigateInsideProject() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let overview = try fixture.file("Overview.md", text: """
            # Overview

            <h2>Native heading</h2>
            <ul><li>First item</li><li>Second item</li></ul>
            <p>Open <a href="Guide.md"><strong>Guide</strong></a> now.</p>
            """)
        let guide = try fixture.file("Guide.md", text: "# Verified destination\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(overview, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.staticTexts["Native heading"].waitForExistence(timeout: 10), preview.debugDescription)
        XCTAssertTrue(preview.staticTexts["First item"].exists, preview.debugDescription)
        let link = preview.links["Guide"]
        XCTAssertTrue(link.waitForExistence(timeout: 10), preview.debugDescription)
        link.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(guide, in: app.windows.firstMatch)
            .waitForExistence(timeout: 10), "The native HTML link must reach the authorized FileTab")
        XCTAssertTrue(preview.staticTexts["Verified destination"].waitForExistence(timeout: 10),
                      "An HTML link rendered inside Markdown opens the target Markdown preview")
    }

    func testDetailsOpenAttributeTracksLiveEdits() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let closed = "# Live HTML\n\n<details><summary>Notes</summary><p>Editable content</p></details>\n"
        let open = closed.replacingOccurrences(of: "<details>", with: "<details open>")
        let file = try fixture.file("Details.md", text: closed)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let details = preview.buttons["bailey.markdown.details"]
        XCTAssertTrue(details.waitForExistence(timeout: 15))
        XCTAssertFalse(preview.staticTexts["Editable content"].exists)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(open)
        XCTAssertTrue(preview.staticTexts["Editable content"].waitForExistence(timeout: 10),
                      "The open attribute must update the existing details control")
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(closed)
        XCTAssertTrue(preview.staticTexts["Editable content"].waitForNonExistence(timeout: 10),
                      "Removing the open attribute must collapse the same details control")
    }

    func testExternalImageRefreshKeepsManualDetailsExpansion() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let badge = try fixture.file("badge.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="120" height="60">
              <rect width="120" height="60" fill="#336699"/>
            </svg>
            """)
        let file = try fixture.file("Readme.md", text: """
            # Section

            <details><summary>Instructions</summary><p>Keep this visible.</p></details>

            <img src="badge.svg" alt="Badge">
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let originalWindow = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: originalWindow)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(originalWindow.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = originalWindow.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.preview").firstMatch
        let details = preview.buttons["bailey.markdown.details"]
        guard details.waitForExistence(timeout: 15) else {
            return XCTFail("The Markdown fixture must display its HTML details control")
        }
        details.click()
        let content = preview.staticTexts["Keep this visible."]
        XCTAssertTrue(content.waitForExistence(timeout: 10))
        let image = preview.buttons["Badge"]
        XCTAssertTrue(image.waitForExistence(timeout: 10), preview.debugDescription)
        let originalWidth = image.frame.width
        XCTAssertGreaterThan(originalWidth, 60, "The fixture SVG must load before the external edit")

        try Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="50" height="50">
              <rect width="50" height="50" fill="#996633"/>
            </svg>
            """.utf8).write(to: badge)
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertEqual(finder.state, .runningForeground,
                       "The fixture must actually activate Finder before returning to Bailey")
        app.activate()
        XCTAssertEqual(app.state, .runningForeground)
        let currentPreview = originalWindow.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.preview").firstMatch
        XCTAssertTrue(currentPreview.waitForExistence(timeout: 10), "The original preview must remain mounted")
        let screenshot = XCTAttachment(screenshot: originalWindow.screenshot())
        screenshot.name = "Original Markdown window after external SVG refresh"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let currentImage = currentPreview.buttons["Badge"]
        let imageUpdated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            currentImage.exists && abs(currentImage.frame.width - originalWidth * 50 / 120) < 6
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [imageUpdated], timeout: 10), .completed,
                       "Window reactivation must reload changed relative images")
        XCTAssertTrue(currentPreview.staticTexts["Keep this visible."].waitForExistence(timeout: 10),
                      "Reloading an image must not collapse an unrelated details control")
    }

    func testRemovingMarkdownImageDoesNotLeaveStaleAttachment() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("badge.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
              <rect width="80" height="40" fill="#446688"/>
            </svg>
            """)
        let file = try fixture.file("Attachment.md", text: "# Attachment\n\n![Badge](badge.svg)\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let badge = preview.buttons["Badge"]
        XCTAssertTrue(badge.waitForExistence(timeout: 10), preview.debugDescription)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("# Attachment\n\nReplaced by text.\n")
        XCTAssertTrue(preview.staticTexts["Replaced by text."].waitForExistence(timeout: 10))
        XCTAssertTrue(badge.waitForNonExistence(timeout: 10),
                      "Removing a Markdown image must discard Textual's old resolved attachment")
    }

    func testHTMLDetailsAndGitHubStyleTableUseNativeControls() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("HTML.md", text: """
            # Native HTML

            <details open><summary>Open section</summary><p>Hello <strong>world</strong>!</p></details>

            <details><summary>Closed section</summary><p>Hidden content</p></details>

            <table><tr><th>Header</th><td>Ordinary cell</td></tr>
            <tr><td>Value</td><td>42</td></tr></table>
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let details = preview.buttons.matching(identifier: "bailey.markdown.details")
        XCTAssertEqual(details.count, 2)
        XCTAssertTrue(preview.staticTexts["Hello world!"].waitForExistence(timeout: 10))
        XCTAssertFalse(preview.staticTexts["Hidden content"].exists)
        details.element(boundBy: 1).click()
        XCTAssertTrue(preview.staticTexts["Hidden content"].waitForExistence(timeout: 10))
        details.element(boundBy: 0).click()
        XCTAssertFalse(preview.staticTexts["Hello world!"].exists)
        XCTAssertTrue(preview.staticTexts["Header"].exists)
    }

    func testSVGUsesIntrinsicPointSizeWithoutLosingRetinaPixels() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let document = try fixture.file("Retina.md", text: """
            # Retina

            ![Red SVG](red.svg)

            Before <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><title>Inline *literal*</title><rect width="40" height="20" fill="#ff0000"/></svg> after.
            """)
        _ = try fixture.file("red.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
              <rect width="40" height="20" fill="#ff0000"/>
            </svg>
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(document, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        for title in ["Red SVG", "Inline *literal*"] {
            let picture = preview.buttons[title]
            XCTAssertTrue(picture.waitForExistence(timeout: 10), preview.debugDescription)
            let tiff = try XCTUnwrap(picture.screenshot().image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
            XCTAssertEqual(picture.frame.width, 40, accuracy: 2,
                           "Retina SVG rasterization must not double the declared display width")
            XCTAssertEqual(CGFloat(bitmap.pixelsWide) / picture.frame.width,
                           try XCTUnwrap(NSScreen.main).backingScaleFactor, accuracy: 0.2)
        }
    }

    func testAnimatedGIFChangesVisibleFramesAndSourceBytesStayUntouched() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let document = try fixture.file("Animated.md", text: "# Animation\n\n![Pulse](pulse.gif)\n")
        let original = try Data(contentsOf: document)
        let gif = fixture.root.appending(path: "pulse.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            gif as CFURL, UTType.gif.identifier as CFString, 2, nil
        ))
        for color in [CGColor(red: 1, green: 0, blue: 0, alpha: 1),
                      CGColor(red: 0, green: 0, blue: 1, alpha: 1)] {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            let frame = try XCTUnwrap(context.makeImage())
            CGImageDestinationAddImage(destination, frame, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.4]
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(document, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let image = preview.buttons["Pulse"]
        XCTAssertTrue(image.waitForExistence(timeout: 10), preview.debugDescription)

        func sampledColor() -> NSColor? {
            guard let tiff = image.screenshot().image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
            return bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
                .usingColorSpace(.deviceRGB)
        }
        func isRed(_ color: NSColor) -> Bool { color.redComponent > 0.7 && color.blueComponent < 0.3 }
        func isBlue(_ color: NSColor) -> Bool { color.blueComponent > 0.7 && color.redComponent < 0.3 }
        if AccessibilitySettings.animatedImagesEnabled {
            var redSeen = false
            var blueSeen = false
            let changingFrames = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let sampled = sampledColor() else { return false }
                redSeen = redSeen || isRed(sampled)
                blueSeen = blueSeen || isBlue(sampled)
                return redSeen && blueSeen
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changingFrames], timeout: 8), .completed,
                           "Animated GIF must display both actual frames, not only a static poster")
        } else {
            let poster = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                sampledColor().map(isRed) == true
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [poster], timeout: 8), .completed)
            let changes = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                sampledColor().map { !isRed($0) } ?? true
            }, object: nil)
            changes.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [changes], timeout: 1.6), .completed,
                           "Disabled system animation must retain the actual first frame")
        }
        XCTAssertEqual(try Data(contentsOf: document), original)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
    }

    func testNativeVideoLoadsOnlyOnDemandAndSupportsSeekPauseAndRelease() async throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let document = try fixture.file("Video.md", text: """
            # Local Video

            <video controls src="clip.mov"></video>
            """)
        let movie = fixture.root.appending(path: "clip.mov")
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frameIndex in 0..<16 {
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32ARGB,
                nil, &pixelBuffer
            ), kCVReturnSuccess)
            let frame = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(frame, [])
            if let bytes = CVPixelBufferGetBaseAddress(frame) {
                memset(bytes, 0xff, CVPixelBufferGetDataSize(frame))
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(input.isReadyForMoreMediaData, "The local video encoder must accept each frame")
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(frameIndex), timescale: 2)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        let asset = AVURLAsset(url: movie)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(document, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let start = preview.buttons["Load Video"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        let player = WorkspaceUITestSupport.element("bailey.markdown.media", in: app)
        XCTAssertFalse(player.exists, "Video must not create an AVPlayer before a user requests it")
        start.click()
        XCTAssertTrue(player.waitForExistence(timeout: 12), preview.debugDescription)
        player.hover()
        let toggle = player.checkBoxes["play/pause"]
        let timeline = player.sliders["timeline"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertTrue(timeline.waitForExistence(timeout: 10))
        let stopped = String(describing: toggle.value ?? "")
        toggle.click()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: toggle.value ?? "") != stopped
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)
        toggle.click()
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: toggle.value ?? "") == stopped
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
        let before = String(describing: timeline.value ?? "")
        timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).click()
        let seeked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: timeline.value ?? "") != before
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [seeked], timeout: 5), .completed,
                       "Video must seek through the native AVKit timeline")
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(player.waitForNonExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.buttons["Load Video"].waitForExistence(timeout: 10),
                      "Video player must release its previous asset on preview dismissal")
    }

    func testRichMarkdownShowsStaticSVGAndLoadsNativeAudioOnDemand() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Paper.md", text: """
            # Offline paper

            ![Constrained SVG](chart.svg)

            <table><tr><th>Measurement</th><td>42</td></tr></table>

            <audio controls src="sound.wav" autoplay loop></audio>

            ```mermaid
            flowchart LR
              Source --> Preview
            ```

            """)
        _ = try fixture.file("chart.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="100" height="30">
              <rect width="100" height="30" fill="blue"/>
            </svg>
            """)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let frameCount: AVAudioFrameCount = 64_000
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(frameCount))
        do {
            let audio = try AVAudioFile(forWriting: fixture.root.appending(path: "sound.wav"), settings: format.settings)
            try audio.write(from: buffer)
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.staticTexts["Offline paper"].waitForExistence(timeout: 10))
        XCTAssertTrue(preview.staticTexts["Measurement"].exists)
        XCTAssertTrue(preview.buttons["Constrained SVG"].waitForExistence(timeout: 10), preview.debugDescription)
        let start = preview.buttons["Load Audio"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        let player = WorkspaceUITestSupport.element("bailey.markdown.media", in: app)
        XCTAssertFalse(player.exists)
        start.click()
        XCTAssertTrue(player.waitForExistence(timeout: 10), preview.debugDescription)
        player.hover()
        let toggle = player.checkBoxes["play/pause"]
        let timeline = player.sliders["timeline"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10),
                      "The native AVKit player must expose its play/pause control")
        XCTAssertTrue(timeline.waitForExistence(timeout: 10),
                      "The native AVKit player must expose its seek timeline")
        let before = String(describing: toggle.value ?? "")
        toggle.click()
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: toggle.value ?? "") != before
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 5), .completed,
                       "Playing audio must change the native AVKit play/pause state")
        toggle.click()
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: toggle.value ?? "") == before
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed,
                       "Pause must restore the actual native AVKit control state")
        let positionBefore = String(describing: timeline.value ?? "")
        timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).click()
        let seeked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: timeline.value ?? "") != positionBefore
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [seeked], timeout: 5), .completed,
                       "Dragging the AVKit timeline must seek within the original local WAV")
        let diagram = WorkspaceUITestSupport.element("bailey.markdown.mermaid", in: app)
        XCTAssertTrue(diagram.waitForExistence(timeout: 10), preview.debugDescription)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(player.waitForNonExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.buttons["Load Audio"].waitForExistence(timeout: 10),
                      "Reopening the Markdown preview must not reuse a retired AVPlayer")
    }
    func testSwitchingBetweenDifferentMarkdownTabsNeverReusesAnotherPreview() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let firstText = "# First document\n\n" + (0..<500).map {
            "First-only paragraph \($0) with **markdown**."
        }.joined(separator: "\n\n")
        let secondText = "# Second document\n\nSecond-only content."
        let first = try fixture.file("First.md", text: firstText)
        let second = try fixture.file("Second.md", text: secondText)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15))
        firstRow.doubleClick()
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 15))
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.staticTexts["First document"].waitForExistence(timeout: 15))

        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(secondRow.waitForExistence(timeout: 15))
        secondRow.doubleClick()
        let secondTab = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(secondTab.waitForExistence(timeout: 15))
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.staticTexts["Second document"].waitForExistence(timeout: 15))
        XCTAssertFalse(preview.staticTexts["First document"].exists,
                       "The second tab must never inherit another file's parsed AST")

        firstTab.click()
        XCTAssertTrue(preview.staticTexts["First document"].waitForExistence(timeout: 15))
        XCTAssertFalse(preview.staticTexts["Second document"].exists,
                       "Returning to the first tab must restore its own preview")
        secondTab.click()
        XCTAssertTrue(preview.staticTexts["Second document"].waitForExistence(timeout: 15))
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), firstText)
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), secondText)
    }

    func testRapidEditsInLongSideBySidePreviewNeverRestoreOlderSnapshot() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let targetLines = 20_000
        func section(_ index: Int) -> [String] {
            ["## Section \(index) 中文 🧪", "",
             "Paragraph \(index) with **emphasis**, العربية, [link](guide.md), and $x_i+y$.", "",
             "> [!NOTE]", "> A mixed-content reading fixture.", "",
             "- [x] Checked", "  - Nested step", "",
             "| 名称 | Value |", "| --- | ---: |", "| 中文 | \(index) |", "",
             "```swift", "let sample = \(index)", "```", "",
             "<details>", "<summary>Method</summary>", "<p>HTML &amp; text</p>", "</details>", "",
             index.isMultiple(of: 4) ? "![Scoped SVG](asset.svg)" : "![Missing resource](missing.png)", ""]
        }
        _ = try fixture.file("asset.svg", text: """
            <svg xmlns="http://www.w3.org/2000/svg" width="80" height="32"><rect width="80" height="32" fill="#0969da"/></svg>
            """)
        _ = try fixture.file("guide.md", text: "# Linked guide\n")
        var lines = ["# Baseline heading", ""]
        for index in 0..<((targetLines - lines.count - 1) / section(0).count) {
            lines += section(index)
        }
        while lines.count < targetLines - 1 { lines.append("") }
        lines.append("## End marker")
        let original = lines.joined(separator: "\n")
        let file = try fixture.file("Rapid-Live.md", text: original)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        tab.rightClick()
        let companion = app.menuItems["Show Side by Side"]
        XCTAssertTrue(companion.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { companion.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        XCTAssertTrue(preview.staticTexts["Baseline heading"].waitForExistence(timeout: 20))
        let end = preview.staticTexts["End marker"]
        editor.click()
        editor.typeKey(.downArrow, modifierFlags: .command)
        let atEnd = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            end.exists && end.frame.intersection(preview.frame).height > 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [atEnd], timeout: 20), .completed,
                       "The real companion must reach the end of the mixed 20,000-line Markdown")
        editor.typeKey(.upArrow, modifierFlags: .command)
        XCTAssertTrue(preview.staticTexts["Baseline heading"].waitForExistence(timeout: 15))

        func replaceHeading(_ heading: String) {
            editor.click()
            editor.typeKey(.upArrow, modifierFlags: .command)
            editor.typeKey(.rightArrow, modifierFlags: [.command, .shift])
            editor.typeText("# " + heading)
        }
        replaceHeading("Intermediate heading")
        replaceHeading("Latest heading")

        XCTAssertTrue(preview.staticTexts["Latest heading"].waitForExistence(timeout: 30),
                      "Only the newest native TextKit revision may be published")
        XCTAssertFalse(preview.staticTexts["Intermediate heading"].exists,
                       "A cancelled background Markdown parse must not restore stale content")
        XCTAssertTrue(preview.staticTexts.containing(
            NSPredicate(format: "value CONTAINS %@", "Paragraph 0")
        ).firstMatch.exists, "A fast heading edit must preserve the long document body")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original,
                       "Live preview must never save an unfinished draft")
    }

    func testMarkdownScrollSynchronizationIsAlwaysOnWithoutFileMenuToggle() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = (0..<80).map { index in
            "## Section \(index)\n\nParagraph \(index) is kept in the original source."
        }.joined(separator: "\n\n")
        let file = try fixture.file("ScrollMenu.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let paragraph = preview.staticTexts["Paragraph 0 is kept in the original source."].firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source, "The menu belongs to this file's source companion")
        XCTAssertGreaterThan(paragraph.frame.intersection(preview.frame).height, 0)
        XCTAssertLessThanOrEqual(paragraph.frame.width, preview.frame.width)
        tab.rightClick()
        XCTAssertTrue(app.menuItems["Outline…"].waitForExistence(timeout: 10),
                      "Inspect the actual Markdown file menu, not an absent menu")
        XCTAssertFalse(app.menuItems["Synchronize Scrolling"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testDoubleClickInsidePreviewTextLocatesActuallyClickedGlyph() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let cases = [
            (name: "Literal", raw: "M", rendered: "M", opening: "", closing: ""),
            (name: "Named", raw: "&amp;", rendered: "&", opening: "", closing: ""),
            (name: "Numeric", raw: "&#x1F680;", rendered: "🚀", opening: "", closing: ""),
            (name: "InlineCode", raw: "M", rendered: "M", opening: "`` ", closing: " ``")
        ]
        let glyphCount = 12
        let target = 9
        let files = try cases.map { entry in
            let prefix = "# Click location\n\n" + entry.opening
            let source = prefix + String(repeating: entry.raw, count: glyphCount) + entry.closing
            return (file: try fixture.file("\(entry.name).md", text: source), source: source,
                    raw: entry.raw, rendered: entry.rendered, prefix: prefix, suffix: entry.closing)
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        for entry in files {
            let row = WorkspaceUITestSupport.fileRow(entry.file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
            app.typeKey("v", modifierFlags: [.command, .shift])
            let paragraph = String(repeating: entry.rendered, count: glyphCount)
            let text = preview.staticTexts.matching(NSPredicate(format: "value == %@", paragraph)).firstMatch
            XCTAssertTrue(text.waitForExistence(timeout: 15))
            XCTAssertLessThan(text.frame.height, 32, "This coordinate targets a known glyph on a single line")
            let fraction = (CGFloat(target) + 0.5) / CGFloat(glyphCount)
            text.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5)).doubleClick()
            guard preview.waitForNonExistence(timeout: 10) else {
                return XCTFail("Double-click must open the source of \(entry.file.lastPathComponent)")
            }
            let editor = window.textViews.firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 10))
            app.typeKey("z", modifierFlags: [])
            XCTAssertEqual(editor.value as? String, entry.prefix
                           + String(repeating: entry.raw, count: target) + "z"
                           + String(repeating: entry.raw, count: glyphCount - target) + entry.suffix)
            XCTAssertEqual(try Data(contentsOf: entry.file), Data(entry.source.utf8))
        }
    }

    func testDoubleClickSecondMergedParagraphLocatesItsOwnOriginalSourceRange() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Title

            Alpha first paragraph content.

            Beta second paragraph content.

            Gamma third paragraph content.
            """
        let file = try fixture.file("MergedLocate.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let merged = preview.staticTexts.containing(NSPredicate(
            format: "value CONTAINS %@", "Beta second paragraph content."
        )).firstMatch
        XCTAssertTrue(merged.waitForExistence(timeout: 10), preview.debugDescription)
        merged.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.5)).doubleClick()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        app.typeKey("z", modifierFlags: [])
        let edited = try XCTUnwrap(editor.value as? String)
        let insertion = (edited as NSString).range(of: "z")
        let beta = (source as NSString).range(of: "Beta second paragraph content.")
        XCTAssertTrue(insertion.location >= beta.location
                      && insertion.location <= NSMaxRange(beta),
                      "The double click must use the actual glyph's source block, not the merged run's first paragraph")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testDoubleClickInCompanionFocusesExistingTextKitWithoutClosingPreview() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Introduction\n\nIntro content.\n\n## Destination\n\nBody after heading.\n"
        let file = try fixture.file("CompanionLocate.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let destination = markdownHeading("destination", in: preview)
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        destination.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).doubleClick()
        XCTAssertTrue(preview.exists,
                      "Double-clicking companion text must preserve the side-by-side Dock layout")
        app.typeKey("x", modifierFlags: [])
        XCTAssertEqual(editor.value as? String,
                       source.replacingOccurrences(of: "## Destination", with: "## xDestination"),
                       "Double-click must focus the already-mounted TextKit caret at its original text")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testDoubleClickOnPlainPreviewHeadingLocatesOriginalSourceText() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Introduction\n\nIntro content.\n\n## Destination\n\nBody after heading.\n"
        let file = try fixture.file("Locate.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let destination = markdownHeading("destination", in: preview)
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        destination.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).doubleClick()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10),
                      "Double-clicking ordinary preview text must switch to the source")
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        app.typeKey("x", modifierFlags: [])
        XCTAssertEqual(editor.value as? String,
                       source.replacingOccurrences(of: "## Destination", with: "## xDestination"),
                       "The caret must land on the original heading text, not its Markdown markers")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source,
                       "Locating source and editing the buffer must not save bytes implicitly")
    }

    func testReaderScrollPositionSurvivesSwitchBackToNativeSource() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = (0..<90).map { index in
            "## Section \(index)\n\nParagraph \(index) with 中文 and 👩‍🚀."
        }.joined(separator: "\n\n")
        let file = try fixture.file("SourceRestore.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let showPreview = app.menus["bailey.tab.file"].menuItems["Show Preview"]
        XCTAssertTrue(showPreview.waitForExistence(timeout: 10))
        showPreview.click()
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        for _ in 0..<8 { preview.swipeUp() }
        app.typeKey("v", modifierFlags: [.command, .shift])
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let sourceScroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        XCTAssertTrue(sourceScroll.waitForExistence(timeout: 10))
        let sourceBar = try XCTUnwrap(sourceScroll.scrollBars.allElementsBoundByIndex.first {
            $0.frame.height > $0.frame.width
        }, "The restored source should expose its actual vertical scroll bar")
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (Double(String(describing: sourceBar.value ?? "")) ?? -1) > 0.08
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 8), .completed,
                       "Switching reader to source must show the same original paragraph")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testPreviewScrollMovesActualSourceViewport() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = (0..<80).map { index in
            "## Section \(index)\n\nParagraph \(index) with regular content and 中文 emoji 🛰️."
        }.joined(separator: "\n\n")
        let file = try fixture.file("PreviewScroll.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let sourceScroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        let sourceVerticalBar = sourceScroll.scrollBars.element(boundBy: 1)
        XCTAssertTrue(sourceVerticalBar.waitForExistence(timeout: 10))
        func value() -> Double {
            Double(String(describing: sourceVerticalBar.value ?? "")) ?? -1
        }
        let before = value()
        XCTAssertEqual(before, 0, accuracy: 0.02,
                       "The source must begin at its actual first line, not an unsettled layout")
        for _ in 0..<6 { preview.swipeUp() }
        let follows = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            value() > before + 0.08
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [follows], timeout: 8), .completed,
                       "Scrolling the native preview must advance the actual TextKit scroll bar")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source,
                       "Scrolling both panes must not modify or save the source bytes")
    }

    func testNativeImageViewerZoomFitAndActualSizePreservesOriginalPNG() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 5200, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 5200, height: 2000))
        let image = try XCTUnwrap(context.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let file = fixture.root.appendingPathComponent("Zoom.png")
        try png.write(to: file)
        let other = try fixture.file("Other.txt", text: "Leave the image tab.")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let inspector = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(inspector.waitForExistence(timeout: 15))
        let window = app.windows.firstMatch
        let margins = inspector.frame.height - inspector.frame.width * 2000 / 5200
        XCTAssertGreaterThan(margins, 30, "The fixture must have vertical margins in Fit")
        let sampleY = margins / (4 * inspector.frame.height)
        func showsImage(_ bitmap: NSBitmapImageRep, at fraction: CGFloat) -> Bool {
            let windowFrame = window.frame
            let frame = inspector.frame
            let column = Int((frame.midX - windowFrame.minX) * CGFloat(bitmap.pixelsWide) / windowFrame.width)
            let row = Int((frame.minY + fraction * frame.height - windowFrame.minY)
                          * CGFloat(bitmap.pixelsHigh) / windowFrame.height)
            guard (0..<bitmap.pixelsWide).contains(column), (0..<bitmap.pixelsHigh).contains(row),
                  let color = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent > 0.6 && color.redComponent > 2 * max(color.greenComponent, color.blueComponent)
        }
        func waitForMargin(toShowImage visible: Bool) {
            let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let bitmap = NSBitmapImageRep(data: window.screenshot().pngRepresentation) else { return false }
                return showsImage(bitmap, at: 0.5) && showsImage(bitmap, at: sampleY) == visible
            }, object: nil)
            let result = XCTWaiter.wait(for: [rendered], timeout: 8)
            if result != .completed { add(XCTAttachment(screenshot: window.screenshot())) }
            XCTAssertEqual(result, .completed, "Expected the former Fit margin to show image: \(visible)")
        }
        waitForMargin(toShowImage: false)
        inspector.rightClick()
        let actual = WorkspaceUITestSupport.menuItem("100%", in: app)
        XCTAssertTrue(actual.waitForExistence(timeout: 5))
        actual.click()
        waitForMargin(toShowImage: true)
        WorkspaceUITestSupport.fileRow(other, in: window).doubleClick()
        XCTAssertTrue(inspector.waitForNonExistence(timeout: 10))
        WorkspaceUITestSupport.fileTab(file, in: window).click()
        XCTAssertTrue(inspector.waitForExistence(timeout: 10))
        waitForMargin(toShowImage: true)
        inspector.doubleClick()
        waitForMargin(toShowImage: false)
        XCTAssertEqual(try Data(contentsOf: file), png)
    }

    func testMermaidDiagramOpensNativeZoomSurfaceAndCloses() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Diagram

            ```mermaid
            flowchart TD
              A[Start] --> B[Finish]
              click A "https://example.invalid"
            ```
            """
        let file = try fixture.file("Inspect.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let diagram = app.buttons["bailey.markdown.mermaid"]
        XCTAssertTrue(diagram.waitForExistence(timeout: 20),
                      "A valid Mermaid diagram must be a native inspectable image")
        diagram.click()
        let close = app.buttons["bailey.image.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let inspector = WorkspaceUITestSupport.element("bailey.image.inspector", in: app)
        XCTAssertTrue(inspector.waitForExistence(timeout: 10))
        inspector.rightClick()
        let actual = WorkspaceUITestSupport.menuItem("100%", in: app)
        XCTAssertTrue(actual.waitForExistence(timeout: 5))
        actual.click()
        let inspectorScreenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        inspectorScreenshot.name = "Native Mermaid image inspector at actual size"
        inspectorScreenshot.lifetime = .keepAlways
        add(inspectorScreenshot)
        close.click()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testHeadingFoldStateFollowsPrependedTextEditsUndoAndPreviewRemount() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Intro

            The initial paragraph.

            ## Folded

            SECRET_AFTER_HEADING

            ## Following

            FOLLOWING_BODY
            """
        let file = try fixture.file("FoldEdits.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window)
            .waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let heading = markdownHeading("folded", in: preview)
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        heading.hover()
        let toggle = preview.buttons["bailey.markdown.fold.folded"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.click()
        XCTAssertEqual(toggle.value as? String, "Collapsed")
        XCTAssertFalse(preview.staticTexts["SECRET_AFTER_HEADING"].exists)

        app.typeKey("v", modifierFlags: [.command, .shift])
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeKey(.upArrow, modifierFlags: .command)
        let prefix = "Inserted paragraph before heading.\n\n"
        editor.typeText(prefix)
        XCTAssertEqual(editor.value as? String, prefix + source)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        XCTAssertEqual(toggle.value as? String, "Collapsed",
                       "Folded heading must retain its identity when earlier text changes")
        XCTAssertFalse(preview.staticTexts["SECRET_AFTER_HEADING"].exists)

        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, source)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        XCTAssertEqual(toggle.value as? String, "Collapsed")
        XCTAssertFalse(preview.staticTexts["SECRET_AFTER_HEADING"].exists)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testMarkdownPreviewMenusRespectRealDockFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let backgroundText = "# Background\n\nBACKGROUND_ONLY\n"
        let text = "# Current\n\nCURRENT_ONLY\n"
        let first = try fixture.file("Background.md", text: backgroundText)
        let second = try fixture.file("Current.md", text: text)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
            clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        for file in [first, second] {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 10))
        }
        let background = WorkspaceUITestSupport.fileTab(first, in: window)
        let current = WorkspaceUITestSupport.fileTab(second, in: window)
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let editor = window.textViews.firstMatch
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let previewItem = WorkspaceUITestSupport.menuItem("Show Preview", in: menu)
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: menu)
        func openGreyMenu(_ tab: XCUIElement, reason: String) {
            tab.rightClick()
            XCTAssertTrue(previewItem.waitForExistence(timeout: 8), reason)
            XCTAssertFalse(previewItem.isEnabled, reason)
            let originalRow = previewItem.frame.midY
            XCUIElement.perform(withKeyModifiers: .option) {
                XCTAssertTrue(split.exists, reason)
                XCTAssertFalse(split.isEnabled, reason)
                XCTAssertEqual(split.frame.midY, originalRow, accuracy: 2, reason)
            }
            let outline = WorkspaceUITestSupport.menuItem("Outline…", in: menu)
            XCTAssertTrue(outline.exists, reason)
            XCTAssertFalse(outline.isEnabled, reason)
        }
        func dismissPopupIfOpen() {
            if menu.exists { app.typeKey(.escape, modifierFlags: []) }
            XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        }
        editor.click()
        XCTAssertEqual(editor.value as? String, text)
        openGreyMenu(background, reason: "A loaded background tab in the same group is not focused")
        app.typeKey("v", modifierFlags: [.command, .shift])
        dismissPopupIfOpen()
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(editor.value as? String, text, "A disabled popup shortcut must not reach the active file")
        openGreyMenu(background, reason: "The same background tab is still unfocused")
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        dismissPopupIfOpen()
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(editor.value as? String, text, "A disabled alternate must not reach the active file")

        let fileMenu = app.menuBars.menuBarItems["File"]
        let systemShow = WorkspaceUITestSupport.menuItem("Show Preview", in: fileMenu)
        let systemSplit = WorkspaceUITestSupport.menuItem("Show Side by Side", in: fileMenu)
        func captureSystemSlot(_ item: XCUIElement, named name: String) {
            let attachment = XCTAttachment(screenshot: item.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let projects = WorkspaceUITestSupport.element("bailey.dock.projects", in: app)
        XCTAssertTrue(projects.waitForExistence(timeout: 8))
        projects.click()
        fileMenu.click()
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(systemSplit.exists)
            XCTAssertTrue(systemSplit.isEnabled, "The File menu can resolve this project's recent document from Projects")
        }
        app.typeKey(.escape, modifierFlags: [])
        openGreyMenu(current, reason: "Projects owns focus although the editor still displays this file")
        let clipboardVersion = NSPasteboard.general.changeCount
        previewItem.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        dismissPopupIfOpen()
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboardVersion,
                       "Clicking the disabled row must not select a neighboring clipboard action")
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(editor.value as? String, text, "A real click on the disabled row must do nothing")

        editor.click()
        XCTAssertEqual(editor.value as? String, text)
        fileMenu.click()
        try WorkspaceUITestSupport.assertOptionAlternate(systemShow, systemSplit)
        captureSystemSlot(systemShow, named: "System File default preview shortcut")
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(systemSplit.isEnabled)
            captureSystemSlot(systemShow, named: "System File held Option in same slot")
        }
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        XCTAssertTrue(preview.staticTexts["CURRENT_ONLY"].waitForExistence(timeout: 12))
        XCTAssertFalse(preview.staticTexts["BACKGROUND_ONLY"].exists)
        XCTAssertEqual(editor.value as? String, text, "The File menu keeps the focused file's source mounted")

        background.click()
        XCTAssertEqual(editor.value as? String, backgroundText)
        let companion = WorkspaceUITestSupport.element("bailey.dock.markdown-preview", in: app)
        XCTAssertTrue(companion.waitForExistence(timeout: 8), "A real second Dock group must stay visible")
        companion.click()
        openGreyMenu(background, reason: "The displayed file is not focused while another Dock group owns focus")
        app.typeKey("v", modifierFlags: [.command, .shift])
        dismissPopupIfOpen()
        XCTAssertEqual(editor.value as? String, backgroundText)
        XCTAssertTrue(preview.staticTexts["CURRENT_ONLY"].exists, "The active companion must not close through the grey popup")
        current.click()
        editor.click()

        fileMenu.click()
        XCUIElement.perform(withKeyModifiers: .option) { XCTAssertFalse(systemSplit.isEnabled) }
        app.typeKey(.escape, modifierFlags: [])
        editor.click()
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))

        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        XCTAssertTrue(preview.staticTexts["CURRENT_ONLY"].waitForExistence(timeout: 12),
                      "The system shortcut also works with all menus closed")
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))

        background.click()
        XCTAssertEqual(editor.value as? String, backgroundText)
        background.rightClick()
        XCTAssertTrue(previewItem.waitForExistence(timeout: 8))
        XCTAssertTrue(previewItem.isEnabled, "The same right-click target enables after receiving actual focus")
        XCUIElement.perform(withKeyModifiers: .option) { XCTAssertTrue(split.isEnabled) }
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: menu.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        capture("File preview option 1 normal")
        XCUIElement.perform(withKeyModifiers: .option) { capture("File preview option 2 held") }
        try WorkspaceUITestSupport.assertOptionAlternate(previewItem, split)
        capture("File preview option 3 released")
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        XCTAssertTrue(preview.staticTexts["BACKGROUND_ONLY"].waitForExistence(timeout: 12))
        XCTAssertEqual(editor.value as? String, backgroundText)

        background.rightClick()
        let source = WorkspaceUITestSupport.menuItem("Show Source", in: menu)
        XCTAssertTrue(source.waitForExistence(timeout: 8))
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(split.exists)
            XCTAssertFalse(split.isEnabled, "An already split file cannot split again")
        }
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, backgroundText, "The focused popup changes only its own file")

        current.click()
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.staticTexts["CURRENT_ONLY"].waitForExistence(timeout: 12),
                      "Closing a popup returns the shortcut to the active File target")
        XCTAssertEqual(try Data(contentsOf: first), Data(backgroundText.utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data(text.utf8))
    }

    func testSystemAndTabPreviewMenusAgreeForTheSameMarkdown() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let readableText = "# Readable\n\nPREVIEW_READABLE\n"
        let readable = try fixture.file("Readable.md", text: readableText)
        let undecodable = try fixture.file("ChooseEncoding.md", text: "")
        let plain = try fixture.file("Plain.txt", text: "PLAIN_ONLY\n")
        let invalidBytes = Data(repeating: 0, count: 64)
        try invalidBytes.write(to: undecodable)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let fileMenu = app.menuBars.menuBarItems["File"]
        let nativePreview = WorkspaceUITestSupport.menuItem("Show Preview", in: fileMenu)
        let nativeSplit = WorkspaceUITestSupport.menuItem("Show Side by Side", in: fileMenu)
        let popup = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let contextualPreview = WorkspaceUITestSupport.menuItem("Show Preview", in: popup)
        let contextualSplit = WorkspaceUITestSupport.menuItem("Show Side by Side", in: popup)
        let contextualOutline = WorkspaceUITestSupport.menuItem("Outline…", in: popup)
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)

        func open(_ url: URL) -> XCUIElement {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            let tab = WorkspaceUITestSupport.fileTab(url, in: window)
            XCTAssertTrue(tab.waitForExistence(timeout: 10))
            return tab
        }

        func assertPreviewMenu(
            _ item: XCUIElement, alternate: XCUIElement, canExecute: Bool
        ) {
            XCTAssertTrue(item.waitForExistence(timeout: 8))
            XCTAssertEqual(item.isEnabled, canExecute)
            XCUIElement.perform(withKeyModifiers: .option) {
                XCTAssertTrue(alternate.exists)
                XCTAssertEqual(alternate.isEnabled, canExecute)
            }
            app.typeKey(.escape, modifierFlags: [])
        }

        let readableTab = open(readable)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, readableText)
        readableTab.rightClick()
        XCTAssertTrue(contextualOutline.waitForExistence(timeout: 8))
        XCTAssertTrue(contextualOutline.isEnabled)
        assertPreviewMenu(contextualPreview, alternate: contextualSplit, canExecute: true)
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        fileMenu.click()
        assertPreviewMenu(nativePreview, alternate: nativeSplit, canExecute: true)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.staticTexts["PREVIEW_READABLE"].waitForExistence(timeout: 10))

        let invalidTab = open(undecodable)
        let encoding = window.staticTexts["Use File → Reopen with Encoding to try another encoding."].firstMatch
        XCTAssertTrue(encoding.waitForExistence(timeout: 10))
        XCTAssertFalse(preview.exists, "The unreadable tab must own the displayed editor before testing File")
        invalidTab.rightClick()
        XCTAssertTrue(contextualOutline.waitForExistence(timeout: 8), "Unreadable Markdown still has the action")
        XCTAssertFalse(contextualOutline.isEnabled, "Opening an outline requires the decoded source")
        assertPreviewMenu(contextualPreview, alternate: contextualSplit, canExecute: false)
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        fileMenu.click()
        assertPreviewMenu(nativePreview, alternate: nativeSplit, canExecute: false)
        app.typeKey("v", modifierFlags: [.command, .shift])
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        XCTAssertTrue(encoding.exists)
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(try Data(contentsOf: undecodable), invalidBytes)

        let plainTab = open(plain)
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, "PLAIN_ONLY\n")
        plainTab.rightClick()
        XCTAssertTrue(popup.waitForExistence(timeout: 8))
        XCTAssertFalse(contextualPreview.exists, "An unsupported file does not gain a disabled preview")
        XCTAssertFalse(contextualOutline.exists, "Plain text does not gain a Markdown outline")
        XCUIElement.perform(withKeyModifiers: .option) { XCTAssertFalse(contextualSplit.exists) }
        app.typeKey(.escape, modifierFlags: [])
    }

    func testSystemFileMenuRecoversAndConvertsRealLegacyMarkdown() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let legacy = try fixture.file("Legacy.md", text: "")
        let bytes = Data([0xD6, 0xD0, 0xCE, 0xC4, 0xC4, 0xDA, 0xC8, 0xDD, 0x0A])
        try bytes.write(to: legacy)
        let neighboring = try fixture.file("Neighbor.txt", text: "Leave these bytes alone.\n")
        let neighborBytes = try Data(contentsOf: neighboring)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(legacy, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(legacy, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        let cue = window.staticTexts["Use File → Reopen with Encoding to try another encoding."]
        XCTAssertTrue(cue.waitForExistence(timeout: 10), "The actual failed decode must point to its only recovery menu")
        XCTAssertFalse(window.textViews.firstMatch.exists)

        let fileMenu = app.menuBars.menuBarItems["File"]
        let reopen = WorkspaceUITestSupport.menuItem("Reopen with Encoding", in: fileMenu)
        let save = WorkspaceUITestSupport.menuItem("Save with Encoding", in: fileMenu)
        func openFileMenu() {
            fileMenu.click()
            XCTAssertTrue(reopen.waitForExistence(timeout: 8))
            XCTAssertTrue(save.exists)
        }
        func choose(_ name: String, in submenu: XCUIElement) {
            submenu.hover()
            let encoding = app.menuItems[name].firstMatch
            XCTAssertTrue(encoding.waitForExistence(timeout: 8))
            encoding.click()
        }

        openFileMenu()
        XCTAssertTrue(reopen.isEnabled)
        XCTAssertFalse(save.isEnabled, "Unreadable bytes cannot be written as a new encoding")
        choose("GBK (CP936)", in: reopen)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, "中文内容\n")
        XCTAssertLessThan(editor.frame.minY - tab.frame.maxY, 14,
                          "The source editor must start at the Dock, without another controls row")
        XCTAssertEqual(try Data(contentsOf: legacy), bytes, "Reopening is not a disk write")

        openFileMenu()
        XCTAssertTrue(save.isEnabled)
        choose("UTF-8 BOM", in: save)
        let converted = Data([0xEF, 0xBB, 0xBF]) + Data("中文内容\n".utf8)
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: legacy)) == converted
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
        XCTAssertEqual(editor.value as? String, "中文内容\n")
        XCTAssertEqual(try Data(contentsOf: neighboring), neighborBytes)

        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        files.click()
        openFileMenu()
        XCTAssertFalse(reopen.isEnabled, "Files must not borrow the encoding target of another visible pane")
        XCTAssertFalse(save.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(try Data(contentsOf: legacy), converted)
    }

    func testChineseOutlineMenuUsesLocalizedLabel() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("中文大纲.md", text: "# 第一节\n\n内容。\n\n## 第二节\n\n尾声。")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "zh-Hans", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.rightClick()
        let outline = app.menuItems["大纲…"]
        XCTAssertTrue(outline.waitForExistence(timeout: 10),
                      "The document tab outline must be localized in Simplified Chinese")
        outline.click()
        let destination = app.buttons["bailey.markdown.outline.第二节"]
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        destination.click()
        XCTAssertTrue(WorkspaceUITestSupport.element(
            "bailey.markdown.preview", in: app
        ).waitForExistence(timeout: 15))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),
                       "# 第一节\n\n内容。\n\n## 第二节\n\n尾声。")
    }

    func testOutlineKeyboardNavigationAndEscapeFromSourceMode() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # First

            FIRST_KB_BODY

            ## Second

            SECOND_KB_BODY

            # Third

            THIRD_KB_BODY
            """
        let file = try fixture.file("OutlineKeys.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeKey(.upArrow, modifierFlags: .command)
        let outlineAction = app.menuItems["Outline…"]
        tab.rightClick()
        XCTAssertTrue(outlineAction.waitForExistence(timeout: 10))
        outlineAction.click()
        let second = app.buttons["bailey.markdown.outline.second"]
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.exists, app.debugDescription)
        if popover.exists {
            let attachment = XCTAttachment(screenshot: popover.screenshot())
            attachment.name = "Markdown outline compact popover"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertLessThan(popover.frame.height, 185, "Three rows should not open a full-height outline")
            let popupFrame = popover.frame, tabFrame = tab.frame
            let gap = min(abs(popupFrame.minY - tabFrame.maxY), abs(popupFrame.maxY - tabFrame.minY))
            XCTAssertLessThan(gap, 22, "The native popover may flip at the screen edge, but stays attached")
            XCTAssertTrue(popupFrame.minX <= tabFrame.midX && popupFrame.maxX >= tabFrame.midX)
            XCTAssertFalse(popover.staticTexts["Outline"].exists)
            print("MARKDOWN_OUTLINE_GEOMETRY popup=\(popupFrame) tab=\(tabFrame) gap=\(gap)")
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(second.waitForNonExistence(timeout: 10),
                      "Escape must dismiss the native outline without navigating")

        tab.rightClick()
        XCTAssertTrue(outlineAction.waitForExistence(timeout: 10))
        outlineAction.click()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let destination = preview.staticTexts["SECOND_KB_BODY"].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(destination.frame.intersection(preview.frame).height, 1,
                             "Arrow and Return must navigate to the selected heading")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testEmptyOutlineStaysCompactInANarrowDockGroup() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "Plain Markdown without headings.\n"
        let file = try fixture.file("EmptyOutline.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let initialWidth = editor.frame.width
        let divider = try XCTUnwrap(window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.filter { $0.frame.height > $0.frame.width }.min {
                abs($0.frame.midX - editor.frame.maxX) < abs($1.frame.midX - editor.frame.maxX)
            })
        let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.click(forDuration: 0.15, thenDragTo: start.withOffset(CGVector(dx: -145, dy: 0)))
        XCTAssertLessThan(editor.frame.width, initialWidth - 70)
        editor.click()
        tab.rightClick()
        let action = app.menuItems["Outline…"]
        XCTAssertTrue(action.waitForExistence(timeout: 8))
        XCTAssertTrue(action.isEnabled, "Readable Markdown need not have headings to open its outline")
        action.click()
        let popup = app.popovers.firstMatch
        XCTAssertTrue(popup.staticTexts["No headings"].waitForExistence(timeout: 8))
        XCTAssertLessThan(popup.frame.height, 125)
        XCTAssertTrue(popup.frame.minX <= tab.frame.midX && popup.frame.maxX >= tab.frame.midX)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popup.waitForNonExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testOutlineTracksCaretAndReadingPositionWithoutChangingTheKeyboardCandidate() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let body = (1...18).map { "Paragraph \($0) at the end of the document." }.joined(separator: "\n\n")
        let chapters = (1...28).map { "## Part \($0)\n\nDistinct paragraph \($0)." }.joined(separator: "\n\n")
        let source = "# Introduction\n\nBeginning.\n\n" + chapters + "\n\n## Last\n\n" + body + "\n"
        let file = try fixture.file("OutlinePosition.md", text: source)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\ntheme-dark = \"Adwaita Dark\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: home.root,
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        let last = app.buttons["bailey.markdown.outline.last"]
        let previous = app.buttons["bailey.markdown.outline.part-28"]
        let currentValue = "Current section, heading level 2"

        func openOutline() {
            tab.rightClick()
            let action = app.menuItems["Outline…"]
            XCTAssertTrue(action.waitForExistence(timeout: 8))
            action.click()
        }

        editor.click()
        editor.typeKey(.downArrow, modifierFlags: .command)
        openOutline()
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        XCTAssertTrue(last.isHittable, "The long list scrolls to the current source chapter on open")
        XCTAssertEqual(last.value as? String, currentValue)
        XCTAssertLessThan(app.popovers.firstMatch.frame.height, 345)
        XCTAssertFalse(app.popovers.firstMatch.staticTexts["Outline"].exists)
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertEqual(last.value as? String, currentValue, "Moving the candidate does not move the reading mark")
        XCTAssertEqual(previous.value as? String, "Heading level 2")
        let dark = XCTAttachment(screenshot: app.popovers.firstMatch.screenshot())
        dark.name = "Markdown outline dark: current and candidate"
        dark.lifetime = .keepAlways
        add(dark)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(editor.exists)

        editor.click()
        editor.typeKey(.upArrow, modifierFlags: .command)
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 12))
        XCTAssertTrue(markdownHeading("introduction", in: preview).waitForExistence(timeout: 10))
        XCTAssertFalse(app.popovers.firstMatch.exists)
        let tail = preview.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "Paragraph 18", "Paragraph 18"
        )).firstMatch
        for _ in 0..<14 {
            if tail.exists, tail.frame.intersection(preview.frame).height > 80 { break }
            preview.swipeUp()
        }
        XCTAssertTrue(tail.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(tail.frame.intersection(preview.frame).height, 80,
                             "The reader must genuinely scroll into the last section")
        openOutline()
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        XCTAssertTrue(last.isHittable)
        XCTAssertEqual(last.value as? String, currentValue, "Real reader scrolling advances the current chapter")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(preview.exists)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testLastFoldedChapterStillShowsGlobalFootnoteAndReturnRevealsReference() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Last chapter

            RETURN_POINT[^note] is hidden after folding.

            HIDDEN_BODY_TEXT

            [^note]: Global note stays visible.
            """
        let file = try fixture.file("FoldedFootnote.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = window.scrollViews.matching(identifier: "bailey.markdown.preview").firstMatch
        let heading = window.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.last-chapter").firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        XCTAssertEqual(heading.label, "Last chapter")
        XCTAssertGreaterThan(heading.frame.intersection(preview.frame).height, 1)
        heading.hover()
        let fold = preview.buttons["bailey.markdown.fold.last-chapter"]
        XCTAssertTrue(fold.waitForExistence(timeout: 10))
        fold.click()
        XCTAssertEqual(fold.value as? String, "Collapsed")
        XCTAssertFalse(preview.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@", "HIDDEN_BODY_TEXT")
        ).firstMatch.exists)

        let note = preview.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@", "Global note stays visible.")
        ).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 10),
                      "Footnotes are a document-level section, never part of the final collapsed heading")
        let back = preview.links["↩"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.click()
        XCTAssertEqual(fold.value as? String, "Expanded")
        let reference = preview.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@", "RETURN_POINT")
        ).firstMatch
        XCTAssertTrue(reference.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(reference.frame.intersection(preview.frame).height, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testUnicodeFootnoteReferencesInsideDefinitionsNavigateBothWays() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Notes\n\nBODY_REFERENCE[^父注].\n\n"
            + (0..<40).map { "Body paragraph \($0)." }.joined(separator: "\n\n")
            + "\n\n[^父注]: FIRST_NESTED_REFERENCE[^STRASSE].\n\n"
            + (0..<30).map { "    Note paragraph \($0)." }.joined(separator: "\n\n")
            + "\n\n    SECOND_NESTED_REFERENCE[^Straße].\n\n"
            + (0..<30).map { "    Later note paragraph \($0)." }.joined(separator: "\n\n")
            + "\n\n    [^Straße]: CHILD_DEFINITION."
        let file = try fixture.file("NestedNotes.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        func visible(_ text: String) {
            let element = preview.staticTexts.matching(
                NSPredicate(format: "value CONTAINS %@", text)
            ).firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 10), text)
            let predicate = NSPredicate { _, _ in
                element.exists && element.frame.intersection(preview.frame).height > 1
            }
            let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, text)
        }
        let parent = preview.links["1"].firstMatch
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.click()
        visible("FIRST_NESTED_REFERENCE")
        let child = preview.links["2"].firstMatch
        XCTAssertTrue(child.waitForExistence(timeout: 10))
        child.click()
        visible("CHILD_DEFINITION")
        let back = preview.links["↩2"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.click()
        visible("SECOND_NESTED_REFERENCE")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testFootnoteReturnNavigatesBackToOriginalReference() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Footnotes\n\nRETURN_TARGET_TEXT[^note] at the beginning.\n\n"
            + (0..<50).map { "A long intervening paragraph \($0) with 中文 content." }
                .joined(separator: "\n\n")
            + "\n\nSECOND_RETURN_TARGET[^note] near the end.\n\n"
            + (0..<30).map { "Another paragraph \($0)." }.joined(separator: "\n\n")
            + "\n\n[^note]: Definition at the end."
        let file = try fixture.file("Return.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let noteLink = preview.links["1"].firstMatch
        XCTAssertTrue(noteLink.waitForExistence(timeout: 10), preview.debugDescription)
        noteLink.click()
        let definition = preview.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@", "Definition at the end.")
        ).firstMatch
        XCTAssertTrue(definition.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(definition.frame.intersection(preview.frame).height, 1,
                             "Clicking footnote reference must show its native definition")
        let back = preview.links["↩"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10),
                      "The footnote needs a native return-to-reference link")
        back.click()
        let reference = preview.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@", "RETURN_TARGET_TEXT")
        ).firstMatch
        XCTAssertTrue(reference.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(reference.frame.intersection(preview.frame).height, 1,
                             "Return link must actually restore the original reference's viewport")
        preview.links["1"].firstMatch.click()
        let secondBack = preview.links["↩2"].firstMatch
        XCTAssertTrue(secondBack.waitForExistence(timeout: 10), preview.debugDescription)
        secondBack.click()
        let second = preview.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@", "SECOND_RETURN_TARGET")
        ).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(second.frame.intersection(preview.frame).height, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testInternalLinkRevealsFoldedAncestorWithoutEditingSource() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Index

            [Jump to hidden section](#nested)

            ## Parent

            Parent body.

            ### Nested

            HIDDEN_DESTINATION_TEXT

            # End

            Finish.
            """
        let file = try fixture.file("FoldLink.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = window.scrollViews.matching(identifier: "bailey.markdown.preview").firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let parent = window.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.parent").firstMatch
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        XCTAssertEqual(parent.label, "Parent")
        XCTAssertGreaterThan(parent.frame.intersection(preview.frame).height, 1)
        parent.hover()
        let fold = preview.buttons["bailey.markdown.fold.parent"]
        XCTAssertTrue(fold.waitForExistence(timeout: 10))
        fold.click()
        XCTAssertEqual(fold.value as? String, "Collapsed")
        XCTAssertFalse(preview.staticTexts["HIDDEN_DESTINATION_TEXT"].exists)

        let link = preview.links["Jump to hidden section"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.click()
        let destination = preview.staticTexts["HIDDEN_DESTINATION_TEXT"].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10),
                      "Internal heading links must reveal collapsed ancestor sections")
        XCTAssertEqual(fold.value as? String, "Expanded")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testOutlineOpensDuplicateHeadingAndFoldsOnlyItsSection() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            # Main

            ## Topic

            FIRST_TOPIC_BODY

            ## Topic

            SECOND_TOPIC_BODY

            ### Child

            CHILD_BODY

            # Tail

            TAIL_BODY
            """
        let file = try fixture.file("Outline.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15),
                      "The file tab must exist before opening its outline")
        tab.rightClick()
        let outlineAction = app.menuItems["Outline…"]
        XCTAssertTrue(outlineAction.waitForExistence(timeout: 10))
        outlineAction.click()
        let destination = app.buttons["bailey.markdown.outline.topic-1"]
        XCTAssertTrue(destination.waitForExistence(timeout: 15),
                      "The native tab outline must distinguish repeated headings")
        let popup = app.popovers.firstMatch
        func rowFill() -> CGFloat? {
            guard let bitmap = NSBitmapImageRep(data: popup.screenshot().pngRepresentation) else { return nil }
            let scale = CGFloat(bitmap.pixelsWide) / popup.frame.width
            let x = Int((destination.frame.maxX - popup.frame.minX - 21) * scale)
            let y = Int((destination.frame.midY - popup.frame.minY) * scale)
            guard (0..<bitmap.pixelsWide).contains(x), (0..<bitmap.pixelsHigh).contains(y),
                  let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
            return (color.redComponent + color.greenComponent + color.blueComponent) / 3
        }
        let ordinaryFill = try XCTUnwrap(rowFill())
        destination.hover()
        WorkspaceUITestSupport.assertPointingHand()
        let hoverFill = try XCTUnwrap(rowFill())
        XCTAssertGreaterThan(abs(hoverFill - ordinaryFill), 0.025,
                             "Pointer hover changes the actual outline row surface")
        let outlineScreenshot = XCTAttachment(screenshot: popup.screenshot())
        outlineScreenshot.name = "Markdown native outline with duplicate headings"
        outlineScreenshot.lifetime = .keepAlways
        add(outlineScreenshot)
        destination.click()

        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let secondBody = preview.staticTexts["SECOND_TOPIC_BODY"].firstMatch
        guard secondBody.waitForExistence(timeout: 10) else {
            return XCTFail("Outline must reveal the selected section: \(preview.debugDescription)")
        }
        XCTAssertGreaterThan(secondBody.frame.intersection(preview.frame).height, 1,
                             "Outline selection must scroll to the requested repeated heading")

        let duplicate = preview.staticTexts.matching(identifier: "Topic").element(boundBy: 1)
        XCTAssertTrue(duplicate.waitForExistence(timeout: 10))
        duplicate.hover()
        let fold = preview.buttons["bailey.markdown.fold.topic-1"]
        XCTAssertTrue(fold.waitForExistence(timeout: 10))
        fold.click()
        XCTAssertEqual(fold.value as? String, "Collapsed")
        XCTAssertTrue(secondBody.waitForNonExistence(timeout: 10))
        XCTAssertFalse(preview.staticTexts["CHILD_BODY"].exists,
                       "A folded heading must also hide descendants")
        XCTAssertTrue(preview.staticTexts["TAIL_BODY"].waitForExistence(timeout: 10),
                      "The next top-level heading must stay visible")
        let foldedScreenshot = XCTAttachment(screenshot: window.screenshot())
        foldedScreenshot.name = "Markdown folded heading with following sections"
        foldedScreenshot.lifetime = .keepAlways
        add(foldedScreenshot)
        fold.click()
        XCTAssertEqual(fold.value as? String, "Expanded")
        XCTAssertTrue(secondBody.waitForExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source,
                       "Folding and navigation must not edit or save source bytes")
    }

    func testAlternatingScrollBetweenCodeHeavyReaderAndSourcePreservesOriginalPositions() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = (0..<64).map { index -> String in
            let prose = "## Section \(index)\n\nParagraph 中文 🛰️ \(index) with **emphasis**."
            guard index.isMultiple(of: 4) else { return prose }
            return prose + "\n\n```swift\nlet number = \(index)\nprint(number)\n```"
        }.joined(separator: "\n\n")
        let file = try fixture.file("Alt.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = window.scrollViews.matching(identifier: "bailey.markdown.preview").firstMatch
        let first = window.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.section-0").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertEqual(first.label, "Section 0")
        XCTAssertGreaterThan(first.frame.intersection(preview.frame).height, 1)
        let sourceScroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        XCTAssertTrue(sourceScroll.waitForExistence(timeout: 10))
        let bar = try XCTUnwrap(sourceScroll.scrollBars.allElementsBoundByIndex.first {
            $0.frame.height > $0.frame.width
        })
        func fraction() -> Double { Double(String(describing: bar.value ?? "")) ?? -1 }
        func awaitFraction(_ predicate: @escaping () -> Bool) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in predicate() }, object: nil
            )], timeout: 8) == .completed
        }
        for _ in 0..<8 { preview.swipeUp() }
        XCTAssertTrue(awaitFraction { fraction() > 0.07 },
                      "Reader scrolling must move the actual native editor")
        for _ in 0..<12 { editor.swipeDown() }
        XCTAssertTrue(awaitFraction { fraction() < 0.04 },
                      "The source editor must scroll back to its beginning")
        XCTAssertTrue(awaitFraction {
            first.exists && first.frame.intersection(preview.frame).height > 1
        }, "Source scrolling back to the top must restore the first rendered heading")
        for _ in 0..<8 { editor.swipeUp() }
        XCTAssertTrue(awaitFraction { fraction() > 0.07 },
                      "Source scroll must continue to work after reader-driven scrolling")
        XCTAssertTrue(awaitFraction {
            !first.exists || first.frame.intersection(preview.frame).height < 1
        }, "The reader must follow source scroll after direction changes")
        for _ in 0..<12 { preview.swipeDown() }
        XCTAssertTrue(awaitFraction { fraction() < 0.04 },
                      "Reader must scroll the source back to top after alternating directions")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testSideBySideScrollTracksOriginalSourcePosition() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = (0..<60).map { index in
            "## Section \(index)\n\nParagraph \(index) with real selectable content and 中文 emoji 🛰️."
        }.joined(separator: "\n\n")
        let file = try fixture.file("Scroll.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let first = markdownHeading("section-0", in: preview)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(first.frame.intersection(preview.frame).height, 1)

        for _ in 0..<8 { editor.swipeUp() }
        let sourceDrivesPreview = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !first.exists || first.frame.intersection(preview.frame).height < 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [sourceDrivesPreview], timeout: 5), .completed,
                       "Scrolling native TextKit source must move the companion preview to the same source block")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source,
                       "Navigation must never save the buffer or alter the original bytes")
    }

    func testSideBySideUpdatesWhileEditingAndUsesTheOriginalSavePath() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "# Initial heading\n"
        let file = try fixture.file("Live.md", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        if !preview.staticTexts["Initial heading"].waitForExistence(timeout: 5) {
            let screenshot = XCTAttachment(screenshot: window.screenshot())
            screenshot.name = "Initial Markdown companion"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTFail("The initial preview did not display its heading. \(preview.debugDescription)")
        }
        XCTAssertTrue(editor.exists)
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("# Updated heading\n")
        XCTAssertTrue(preview.staticTexts["Updated heading"].waitForExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, "# Updated heading\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
        app.typeKey("s", modifierFlags: .command)
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "# Updated heading\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
    }

    func testFileMenuPreviewsMDXWithoutSavingAndKeepsTheNativeUndo() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "---\nname: skill\n---\n# Native Markdown preview\n\n<Widget value={1} />\n"
        let markdown = try fixture.file("SKILL.mdx", text: source)
        let plain = try fixture.file("plain.txt", text: "plain")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let fileMenu = app.menuBars.menuBarItems["File"]
        let showPreview = app.menuItems["Show Preview"]
        let showSource = app.menuItems["Show Source"]
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)

        guard fileMenu.waitForExistence(timeout: 10) else { return XCTFail("File menu is not accessible") }
        fileMenu.click()
        XCTAssertTrue(showPreview.exists)
        XCTAssertFalse(showPreview.isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        let plainRow = WorkspaceUITestSupport.fileRow(plain, in: window)
        XCTAssertTrue(plainRow.waitForExistence(timeout: 20))
        plainRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(plain, in: window).waitForExistence(timeout: 15))
        fileMenu.click()
        XCTAssertTrue(showPreview.exists)
        XCTAssertFalse(showPreview.isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        let markdownRow = WorkspaceUITestSupport.fileRow(markdown, in: window)
        markdownRow.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(markdown, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        fileMenu.click()
        XCTAssertTrue(showPreview.isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        editor.click()
        editor.typeKey(.downArrow, modifierFlags: .command)
        editor.typeText("temporary")
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        XCTAssertTrue(preview.staticTexts["Native Markdown preview"].waitForExistence(timeout: 15))
        XCTAssertEqual(try String(contentsOf: markdown, encoding: .utf8), source)
        XCTAssertTrue(tab.exists)

        fileMenu.click()
        XCTAssertTrue(showSource.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 15))
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertTrue((editor.value as? String)?.hasSuffix("temporary") == true)
        editor.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(try String(contentsOf: markdown, encoding: .utf8), source)
    }
}

import AppKit
import SwiftTreeSitter
import TreeSitterClient
import XCTest
@testable import Bailey

@MainActor
final class NativeEditorCompositionTests: XCTestCase {
    func testParserCoordinatesFollowNativeLFEquivalenceAcrossLiveSeparatorsAndReset() async throws {
        let initial = "let first = 1\r\nlet second = 2\n// 中文 👋 e\u{301}\n"
        let editor = NativeCodeTextView()
        editor.string = initial
        editor.updateSyntaxHighlighting(for: "fixture.swift")
        defer { editor.retireNativeDocument() }
        let storage = try XCTUnwrap(editor.textStorage)
        let client = try XCTUnwrap(editor.syntaxCoordinator?.tsClient)
        let transform = editor.syntaxPoint(at:)
        let oracle = Parser()
        try oracle.setLanguage(XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift")).parser)
        func validate(shared: Bool) async throws {
            XCTAssertEqual(editor.nativeLineIndexForGitLF() != nil, shared)
            let text = storage.string
            var row = 0, column = 0
            for (offset, unit) in text.utf16.enumerated() {
                XCTAssertEqual(transform(offset), Point(row: row, column: column))
                if unit == 10 { row += 1; column = 0 } else { column += 2 }
            }
            XCTAssertEqual(transform(storage.length), Point(row: row, column: column))
            XCTAssertNil(transform(storage.length + 1))
            let actual = try await client.syntaxSnapshot().tree
            let expected = try XCTUnwrap(oracle.parse(text)?.rootNode)
            XCTAssertEqual(actual.rootNode?.sExpressionString, expected.sExpressionString)
            XCTAssertEqual(actual.rootNode?.pointRange, expected.pointRange)
        }
        try await validate(shared: true)
        let lf = (initial as NSString).range(of: "\r\n").location + 1
        editor.insertText("", replacementRange: NSRange(location: lf, length: 1)) // CRLF → bare CR.
        try await validate(shared: false)
        editor.insertText("\n", replacementRange: NSRange(location: lf, length: 0))
        try await validate(shared: true)
        let added = "\u{000C}\u{0085}\u{2028}\u{2029}"
        editor.insertText(added, replacementRange: NSRange(location: lf + 2, length: 0))
        try await validate(shared: false)
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "")
        try await validate(shared: true)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: initial)
        try await validate(shared: true)
        XCTAssertEqual(Data(storage.string.utf8), Data(initial.utf8))
    }

    func testLongParagraphAndSeparatedNativeBatchUseOneRealCharacterRange() async throws {
        let parser = Parser()
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        try parser.setLanguage(language.parser)
        let lines = "let first = 1\r\n// 中文 👋\nlet second = 2\r\n"
        let start = (lines as NSString).range(of: "1")
        let end = (lines as NSString).range(of: "2")
        let long = "//" + String(repeating: "a", count: 262_141) + "\n"
        for kind in ["long", "native-last", "native-first"] {
            let source = kind == "long" ? long : lines
            let original = source as NSString
            let storage = NSTextStorage(string: source)
            let content = SourceContentStorage()
            content.install(storage, paragraphs: SourceContentStorage.longParagraphs(
                in: original, from: 0, to: original.length
            ), index: SourceContentStorage.InitialIndex(original))
            let editor = NativeCodeTextView(contentStorage: content)
            defer { editor.retireNativeDocument() }
            editor.updateSyntaxHighlighting(for: "fixture.swift")
            let coordinator = try XCTUnwrap(editor.syntaxCoordinator)
            _ = try await coordinator.tsClient.syntaxSnapshot().tree
            var events: [(range: NSRange, inserted: String, removed: String?)] = []
            editor.onCharacterEdit = { range, inserted, precise in events.append((range, inserted, precise?.removed)) }
            let affected: NSRange
            let expected = NSMutableString(string: source)
            if kind == "long" {
                affected = NSRange(location: 4, length: 1)
                editor.insertText("!", replacementRange: affected)
                expected.replaceCharacters(in: affected, with: "!")
            } else {
                affected = NSUnionRange(start, end)
                storage.beginEditing()
                if kind == "native-last" {
                    storage.replaceCharacters(in: start, with: "7")
                    editor.insertText("8", replacementRange: end)
                } else {
                    editor.insertText("7", replacementRange: start)
                    storage.replaceCharacters(in: end, with: "8")
                }
                storage.endEditing()
                expected.replaceCharacters(in: start, with: "7")
                expected.replaceCharacters(in: end, with: "8")
            }
            XCTAssertEqual(events.count, 1, kind)
            let actual = try XCTUnwrap(events.first)
            XCTAssertEqual(actual.range, affected, kind)
            XCTAssertEqual(actual.inserted, expected.substring(with: affected), kind)
            if kind == "long" {
                XCTAssertEqual(actual.removed, "a")
            } else {
                XCTAssertNil(actual.removed, "A proposed single replacement cannot prove this batch's removed text")
            }
            XCTAssertTrue(storage.string.utf8.elementsEqual((expected as String).utf8), kind)
            let current = try await coordinator.tsClient.syntaxSnapshot().tree
            let oracle = try XCTUnwrap(parser.parse(expected as String)?.rootNode)
            XCTAssertEqual(current.rootNode?.sExpressionString, oracle.sExpressionString, kind)
            XCTAssertEqual(current.rootNode?.pointRange, oracle.pointRange, kind)
        }
    }

    func testBulkNativeCharacterEditOnlyBorrowsAnExactAcceptedReplacement() throws {
        let prefix = "outside\r\n"
        let old = "to be edited"
        let suffix = "\r\nuntouched"
        let run = String(repeating: "界👩🏽‍💻", count: 1_100)
        let proposal = run + "e\u{323}\u{301}"
        let acceptedWithSameCanonicalText = run + "e\u{301}\u{323}"
        XCTAssertEqual(proposal, acceptedWithSameCanonicalText)
        XCTAssertFalse(proposal.utf8.elementsEqual(acceptedWithSameCanonicalText.utf8))
        for accepted in [proposal, acceptedWithSameCanonicalText] {
            let editor = NativeCodeTextView()
            editor.string = prefix + old + suffix
            defer { editor.retireNativeDocument() }
            let affected = NSRange(location: prefix.utf16.count, length: old.utf16.count)
            var events: [(NSRange, String, NativeCodeTextView.CharacterReplacement?)] = []
            editor.onCharacterEdit = { events.append(($0, $1, $2)) }
            if accepted.utf8.elementsEqual(proposal.utf8) {
                editor.insertText(proposal, replacementRange: affected)
            } else {
                // The same aggregate range and length do not prove that the
                // native storage accepted the proposed byte sequence.
                XCTAssertTrue(editor.shouldChangeText(in: affected, replacementString: proposal))
                let storage = try XCTUnwrap(editor.textStorage)
                storage.replaceCharacters(in: affected, with: accepted)
                editor.didChangeText()
            }
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(event.0, affected)
            XCTAssertTrue(event.1.utf8.elementsEqual(accepted.utf8))
            XCTAssertTrue(editor.string.utf8.elementsEqual((prefix + accepted + suffix).utf8))
            if accepted.utf8.elementsEqual(proposal.utf8) {
                XCTAssertEqual(event.2?.removed, old)
                XCTAssertTrue(try XCTUnwrap(event.2?.inserted).utf8.elementsEqual(proposal.utf8))
            } else {
                XCTAssertNil(event.2)
            }
        }
    }

    func testNativeEditMetadataAndPrechangeCoverageAcrossInputUndoAndComposition() throws {
        @MainActor final class EditDelegate: NSObject, NSTextViewDelegate {
            var prechanges = 0

            func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange,
                          replacementString: String?) -> Bool {
                prechanges += 1
                return true
            }

            func undoManager(for view: NSTextView) -> UndoManager? { view.undoManager }
        }

        let original = "first second third\n"
        let cases: [(String, String, @MainActor (NativeCodeTextView) -> Void)] = [
            ("insert", "X" + original, { $0.insertText("X", replacementRange: NSRange(location: 0, length: 0)) }),
            ("paste", "first 中文👋 third\n", {
                $0.insertText("中文👋", replacementRange: NSRange(location: 6, length: 6))
            }),
            ("delete", "firstsecond third\n", {
                $0.setSelectedRange(NSRange(location: 6, length: 0))
                $0.deleteBackward(nil)
            }),
            ("selectAll", "replacement\n", {
                $0.selectAll(nil)
                $0.insertText("replacement\n", replacementRange: .notFound)
            }),
            ("composition", "你" + original, {
                $0.setSelectedRange(NSRange(location: 0, length: 0))
                $0.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
                $0.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
                $0.insertText("你", replacementRange: .notFound)
                $0.unmarkText()
            }),
            ("multipleSelections", "X second X\n", {
                $0.selectedRanges = [NSValue(range: NSRange(location: 0, length: 5)),
                                     NSValue(range: NSRange(location: 13, length: 5))]
                $0.insertText("X", replacementRange: .notFound)
            }),
            ("programmaticAppend", original + "tail", { XCTAssertTrue($0.appendDocumentText("tail")) })
        ]
        for (label, expected, apply) in cases {
            let editor = NativeCodeTextView()
            editor.string = original
            let delegate = EditDelegate()
            editor.delegate = delegate
            var previous = original
            var callbacks = 0
            editor.onCharacterEdit = { [weak editor] previousRange, replacement, _ in
                guard let editor, let storage = editor.textStorage else { return }
                callbacks += 1
                let range = storage.editedRange
                let priorLength = range.length - storage.changeInLength
                guard priorLength >= 0, range.location != NSNotFound,
                      range.location + priorLength <= (previous as NSString).length,
                      NSMaxRange(range) <= storage.length else {
                    XCTFail("Invalid native post-edit metadata for \(label)")
                    return
                }
                XCTAssertGreaterThanOrEqual(previousRange.location, range.location)
                XCTAssertLessThanOrEqual(NSMaxRange(previousRange), range.location + priorLength)
                let inserted = NSRange(location: previousRange.location, length: replacement.utf16.count)
                XCTAssertEqual(replacement, storage.mutableString.substring(with: inserted))
                let reconstructed = NSMutableString(string: previous)
                reconstructed.replaceCharacters(in: previousRange, with: replacement)
                XCTAssertEqual(Data((reconstructed as String).utf8), Data(editor.string.utf8), label)
                previous = editor.string
            }
            apply(editor)
            editor.breakUndoCoalescing()
            XCTAssertGreaterThan(callbacks, 0, label)
            XCTAssertEqual(Data(editor.string.utf8), Data(expected.utf8), label)
            print("AUDIT_NATIVE_EDIT_EVENTS action=\(label) phase=forward callbacks=\(callbacks) prechanges=\(delegate.prechanges)")
            let undo = try XCTUnwrap(editor.undoManager)
            XCTAssertTrue(undo.canUndo, label)
            for (phase, action, text) in [("undo", { undo.undo() }, original),
                                           ("redo", { undo.redo() }, expected)] {
                callbacks = 0
                delegate.prechanges = 0
                action()
                XCTAssertGreaterThan(callbacks, 0, label)
                XCTAssertEqual(Data(editor.string.utf8), Data(text.utf8), "\(label) \(phase)")
                print("AUDIT_NATIVE_EDIT_EVENTS action=\(label) phase=\(phase) callbacks=\(callbacks) prechanges=\(delegate.prechanges)")
            }
        }
    }

    private func beginComposition(_ editor: NativeCodeTextView) {
        editor.string = "before after"
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: 7, length: 0))
        editor.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func beginComposition(_ editor: NSTextView) {
        editor.string = "before after"
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: 7, length: 0))
        editor.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func testUnmarkAcceptsCompositionLikeSystemTextViewAndClearsMarking() throws {
        let editor = NativeCodeTextView()
        let reference = NSTextView()
        let font = NSFont.monospacedSystemFont(ofSize: 19, weight: .regular)
        editor.font = font
        editor.textColor = .systemBlue
        editor.markedTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue,
                                      .foregroundColor: NSColor.systemRed]
        beginComposition(editor)
        beginComposition(reference)
        XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8))
        reference.unmarkText()
        editor.unmarkText()
        XCTAssertEqual(reference.string, "before 中文👋after")
        XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8))
        XCTAssertFalse(editor.hasMarkedText())
        let text = try XCTUnwrap(editor.nativeContentManager.attributedString(in: nil))
        XCTAssertNil(text.attribute(.underlineStyle, at: 7, effectiveRange: nil))
        XCTAssertEqual(text.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor, .systemBlue)
        XCTAssertEqual(text.attribute(.font, at: 7, effectiveRange: nil) as? NSFont, font)
        editor.unmarkText()
        XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8))
    }

    func testCompositionWithImplicitReplacementReplacesSelectedTextAndRestoresUndo() throws {
        let editor = NativeCodeTextView()
        let reference = NSTextView()
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        let native = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        native.isReleasedWhenClosed = false
        defer { host.close(); native.close() }
        host.contentView = editor
        native.contentView = reference
        editor.allowsUndo = true
        reference.allowsUndo = true
        editor.string = "before after"
        reference.string = "before after"
        editor.setSelectedRange(NSRange(location: 7, length: 5))
        reference.setSelectedRange(NSRange(location: 7, length: 5))
        XCTAssertEqual(editor.selectedRange(), reference.selectedRange())
        editor.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0), replacementRange: .notFound)
        reference.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0), replacementRange: .notFound)
        XCTAssertEqual(editor.string, reference.string, "Composing over a selection must replace, not duplicate it")
        editor.unmarkText()
        reference.unmarkText()
        XCTAssertEqual(editor.string, reference.string)
        editor.undoManager?.undo()
        reference.undoManager?.undo()
        XCTAssertEqual(editor.string, reference.string)
        XCTAssertEqual(editor.string, "before after")
    }

    func testAttachedInputGeometryRemainsUsable() throws {
        let editor = NativeCodeTextView()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 240))
        scroll.documentView = editor
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        editor.string = "hello 中文 👋\nsecond line\n"
        window.orderFront(nil)
        scroll.layoutSubtreeIfNeeded()
        editor.nativeLayoutManager.ensureLayout(for: editor.nativeContentManager.documentRange)
        var actual = NSRange(location: NSNotFound, length: 0)
        let requested = NSRange(location: 0, length: editor.string.utf16.count)
        let rect = editor.firstRect(forCharacterRange: requested, actualRange: &actual)
        XCTAssertFalse(rect.isEmpty)
        XCTAssertNotEqual(actual.location, NSNotFound, "Multiline queries must return the first line's actual range")
        XCTAssertLessThan(actual.length, requested.length)
        let index = editor.characterIndex(for: CGPoint(x: rect.minX + 2, y: rect.midY))
        XCTAssertTrue(index >= 0 && index < editor.string.utf16.count, "\(index)")
    }

    func testInputGeometryAfterEditorDetachesDoesNotUseDisposedWindow() {
        let editor = NativeCodeTextView()
        editor.string = "中文 👋"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor
        window.layoutIfNeeded()
        window.contentView = nil
        XCTAssertNil(editor.window)
        XCTAssertEqual(editor.characterIndex(for: .zero), NSNotFound)
        XCTAssertEqual(editor.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil), .zero)
        window.close()
    }

    func testUnicodeCompositionSelectionMatrixMatchesSystem() throws {
        let initial = "α👩🏽‍💻Z\r\n尾巴"
        let selectedRanges = [
            NSRange(location: 0, length: 0),
            (initial as NSString).range(of: "👩🏽‍💻"),
            (initial as NSString).range(of: "尾巴"),
        ]
        for range in selectedRanges {
            for completesWithInsert in [false, true] {
                let editor = NativeCodeTextView()
                let reference = NSTextView()
                editor.allowsUndo = true
                reference.allowsUndo = true
                let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
                let native = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
                host.isReleasedWhenClosed = false
                native.isReleasedWhenClosed = false
                defer { host.close(); native.close() }
                host.contentView = editor
                native.contentView = reference
                editor.string = initial
                reference.string = initial
                editor.setSelectedRange(range)
                reference.setSelectedRange(range)
                let candidate = "👋e\u{301}"
                editor.setMarkedText(candidate, selectedRange: NSRange(location: (candidate as NSString).length, length: 0), replacementRange: .notFound)
                reference.setMarkedText(candidate, selectedRange: NSRange(location: (candidate as NSString).length, length: 0), replacementRange: .notFound)
                editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
                reference.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
                XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8), "mark \(range)")
                if completesWithInsert {
                    editor.insertText("完成", replacementRange: .notFound)
                    reference.insertText("完成", replacementRange: .notFound)
                } else {
                    editor.unmarkText()
                    reference.unmarkText()
                }
                XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8), "finish \(range), \(completesWithInsert)")
                editor.undoManager?.undo()
                reference.undoManager?.undo()
                XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8), "undo \(range), \(completesWithInsert)")
                editor.undoManager?.redo()
                reference.undoManager?.redo()
                XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8), "redo \(range), \(completesWithInsert)")
            }
        }
    }

    func testDirectUnmarkUndoMatchesNativeTextView() throws {
        for replacedLength in [0, 5] {
            let editor = NativeCodeTextView()
            let reference = NSTextView()
            editor.allowsUndo = true
            reference.allowsUndo = true
            let editorWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                                        styleMask: [.titled], backing: .buffered, defer: false)
            let referenceWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                                           styleMask: [.titled], backing: .buffered, defer: false)
            editorWindow.isReleasedWhenClosed = false
            referenceWindow.isReleasedWhenClosed = false
            defer { editorWindow.close(); referenceWindow.close() }
            editorWindow.contentView = editor
            referenceWindow.contentView = reference
            editor.string = "before after"
            reference.string = "before after"
            let range = NSRange(location: 7, length: replacedLength)
            editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: range)
            reference.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: range)
            editor.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0), replacementRange: .notFound)
            reference.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0), replacementRange: .notFound)
            editor.unmarkText()
            reference.unmarkText()
            XCTAssertEqual(editor.string, reference.string)
            let expectedUndo = reference.undoManager?.canUndo ?? false
            XCTAssertEqual(editor.undoManager?.canUndo ?? false, expectedUndo,
                           "Accepting a completed composition should keep native undo semantics")
            if expectedUndo {
                editor.undoManager?.undo()
                reference.undoManager?.undo()
                XCTAssertEqual(editor.string, reference.string)
                editor.undoManager?.redo()
                reference.undoManager?.redo()
                XCTAssertEqual(editor.string, reference.string)
            }
        }
    }

    func testCompositionReplacingExistingTextRestoresOriginalOnUndo() throws {
        let editor = NativeCodeTextView()
        let reference = NSTextView()
        editor.allowsUndo = true
        reference.allowsUndo = true
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                            styleMask: [.titled], backing: .buffered, defer: false)
        let native = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        native.isReleasedWhenClosed = false
        defer { host.close(); native.close() }
        host.contentView = editor
        native.contentView = reference
        editor.string = "before after"
        reference.string = "before after"
        let range = NSRange(location: 7, length: 5)
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: range)
        reference.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: range)
        editor.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0), replacementRange: .notFound)
        reference.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0), replacementRange: .notFound)
        editor.insertText("完成", replacementRange: .notFound)
        reference.insertText("完成", replacementRange: .notFound)
        XCTAssertEqual(editor.string, reference.string)
        editor.undoManager?.undo()
        reference.undoManager?.undo()
        XCTAssertEqual(editor.string, reference.string)
        XCTAssertEqual(reference.string, "before after")
        editor.undoManager?.redo()
        reference.undoManager?.redo()
        XCTAssertEqual(editor.string, reference.string)
    }

    func testFinalCompositionDefaultAndExplicitRangesMatchSystemAndKeepUndo() throws {
        for replacement in [NSRange(location: NSNotFound, length: 0),
                            NSRange(location: 7, length: 4), NSRange(location: 0, length: 11)] {
            let editor = NativeCodeTextView()
            let reference = NSTextView()
            beginComposition(editor)
            beginComposition(reference)
            reference.insertText("完成", replacementRange: replacement)
            editor.insertText("完成", replacementRange: replacement)
            XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8), "\(replacement)")
            XCTAssertFalse(editor.hasMarkedText())
            editor.breakUndoCoalescing()
            let undo = try XCTUnwrap(editor.undoManager)
            XCTAssertTrue(undo.canUndo)
            undo.undo()
            XCTAssertEqual(editor.string, "before after")
            undo.redo()
            XCTAssertEqual(Data(editor.string.utf8), Data(reference.string.utf8))
        }
    }


    func testNativeIMEExposesPrecisePrechangeRangesIncludingUnrelatedCommit() throws {
        @MainActor final class TracedView: NativeCodeTextView {
            var before: [(NSRange, String)] = []
            override func shouldChangeText(in affectedCharRange: NSRange,
                                           replacementString: String?) -> Bool {
                let accepted = super.shouldChangeText(in: affectedCharRange,
                                                      replacementString: replacementString)
                if accepted, let storage = textStorage,
                   affectedCharRange.location != NSNotFound,
                   NSMaxRange(affectedCharRange) <= storage.length {
                    before.append((affectedCharRange,
                                   storage.attributedSubstring(from: affectedCharRange).string))
                }
                return accepted
            }
        }
        let original = "prefix before 中文👩🏽‍💻 then suffix"
        for final in [NSRange.notFound, NSRange(location: 0, length: 6),
                      NSRange(location: 22, length: 4)] {
            let editor = TracedView()
            editor.string = original
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 200),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = editor
            var actual: [(NSRange, String)] = []
            editor.onCharacterEdit = { range, value, _ in actual.append((range, value)) }
            editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: 7, length: 6))
            editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                 replacementRange: .notFound)
            editor.insertText("你", replacementRange: final)
            XCTAssertEqual(editor.before.count, actual.count,
                           "Each AppKit mutation must expose its old range before editing")
            let replay = NSMutableString(string: original)
            for (prior, after) in zip(editor.before, actual) {
                XCTAssertEqual(prior.0, after.0,
                               "Pre-edit and post-edit coordinates must share one UTF-16 truth")
                XCTAssertEqual(replay.substring(with: prior.0), prior.1)
                replay.replaceCharacters(in: prior.0, with: after.1)
            }
            XCTAssertEqual(replay as String, editor.string)
        }
    }

    func testEightMiBOriginalTextIMEAtStartMiddleAndEndKeepsExactUndo() {
        let line = String(repeating: "a", count: 4095) + "\n"
        let original = String(repeating: line, count: 2048)
        XCTAssertEqual(original.utf8.count, 8 << 20)
        let editor = NativeCodeTextView()
        editor.string = original
        for offset in [4, original.utf16.count / 2, original.utf16.count - 4] {
            editor.setSelectedRange(NSRange(location: offset, length: 0))
            editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: .notFound)
            editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                 replacementRange: .notFound)
            editor.insertText("你🐈", replacementRange: .notFound)
            editor.breakUndoCoalescing()
            XCTAssertEqual(editor.textStorage?.length, (8 << 20) + 3)
            XCTAssertEqual(editor.textStorage?.attributedSubstring(
                from: NSRange(location: offset, length: 3)).string, "你🐈")
            XCTAssertTrue(editor.undoManager?.canUndo == true)
            editor.undoManager?.undo()
            XCTAssertEqual(editor.string, original, "Undo must restore entire 8 MiB at offset \(offset)")
            editor.undoManager?.redo()
            XCTAssertEqual(editor.textStorage?.attributedSubstring(
                from: NSRange(location: offset, length: 3)).string, "你🐈")
            editor.undoManager?.undo()
            XCTAssertEqual(editor.string, original)
        }
    }

    func testNativeMultipleSelectionsShareDocumentAndUndo() throws {
        let editor = NativeCodeTextView()
        editor.string = "first second third"
        editor.selectedRanges = [NSValue(range: NSRange(location: 0, length: 5)),
                                 NSValue(range: NSRange(location: 13, length: 5))]
        XCTAssertEqual(editor.selectedRanges.map(\.rangeValue),
                       [NSRange(location: 0, length: 5), NSRange(location: 13, length: 5)])
        editor.insertText("X", replacementRange: .notFound)
        editor.breakUndoCoalescing()
        XCTAssertEqual(editor.string, "X second X")
        XCTAssertEqual(editor.nativeLayoutManager.textSelections.count, 2)
        editor.insertText("Y", replacementRange: .notFound)
        XCTAssertEqual(editor.string, "XY second XY")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "X second X")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "first second third")
        editor.undoManager?.redo()
        editor.undoManager?.redo()
        XCTAssertEqual(editor.string, "XY second XY")
    }

    func testOrdinaryInputAndSelectedReplacementKeepUndo() throws {
        let editor = NativeCodeTextView()
        editor.string = "before after"
        editor.insertText("中文👋", replacementRange: NSRange(location: 0, length: 6))
        editor.breakUndoCoalescing()
        XCTAssertEqual(editor.string, "中文👋 after")
        let undo = try XCTUnwrap(editor.undoManager)
        undo.undo()
        XCTAssertEqual(editor.string, "before after")
        undo.redo()
        XCTAssertEqual(editor.string, "中文👋 after")
    }
}

final class TextEditDeltaTests: XCTestCase {
    func testFastDifferenceDoesNotReadTheNativeString() {
        let baseline = String(repeating: "a", count: 1 << 20)
        var reads = 0
        func text() -> String {
            reads += 1
            return baseline
        }
        var delta = TextEditDelta()
        XCTAssertTrue(delta.differs(length: baseline.utf16.count + 1, text: text(), from: baseline))
        delta.record(removing: "a", inserting: "b")
        XCTAssertTrue(delta.differs(length: baseline.utf16.count, text: text(), from: baseline))
        XCTAssertEqual(reads, 0)
        delta.record(removing: "b", inserting: "a")
        XCTAssertFalse(delta.differs(length: baseline.utf16.count, text: text(), from: baseline))
        XCTAssertEqual(reads, 1)
    }

    func testSameFrequencyAndCanonicalEqualityStillRequireExactCodeUnits() {
        let original = "e\u{0301}\u{0327}🙂\r\n"
        let reordered = "e\u{0327}\u{0301}🙂\r\n"
        XCTAssertEqual(original, reordered)
        XCTAssertNotEqual(Array(original.utf16), Array(reordered.utf16))
        var delta = TextEditDelta()
        delta.record(removing: original, inserting: reordered)
        XCTAssertTrue(delta.differs(length: reordered.utf16.count, text: reordered, from: original))
        delta.record(removing: reordered, inserting: original)
        XCTAssertFalse(delta.differs(length: original.utf16.count, text: original, from: original))
    }

    func testPublishedSnapshotKeepsSubsequentEditsRelativeToTheNewBase() {
        let written = "B\r\n🙂", current = "C\r\n🙂"
        var delta = TextEditDelta()
        delta.record(removing: "A", inserting: "B")
        let snapshot = delta
        delta.record(removing: "B", inserting: "C")
        delta.rebase(onto: snapshot)
        func nativeText() -> String {
            XCTFail("The known differential must not materialize the entire native string")
            return current
        }
        XCTAssertTrue(delta.differs(length: current.utf16.count, text: nativeText(), from: written))
        delta.record(removing: "C", inserting: "B")
        XCTAssertFalse(delta.differs(length: written.utf16.count, text: written, from: written))
    }

    func testUnknownEditsOrSnapshotsDoNotReestablishTheTallyUntilExactRevert() {
        let original = "A\r\n🙂", changed = "B\r\n🙂"
        var unknown = TextEditDelta()
        unknown.invalidate()
        var current = TextEditDelta()
        current.record(removing: "A", inserting: "B")
        for (present, written) in [(unknown, current), (current, unknown)] {
            var delta = present
            delta.rebase(onto: written)
            XCTAssertFalse(delta.record(removing: "A", inserting: "B"))
            XCTAssertTrue(delta.differs(length: changed.utf16.count, text: changed, from: original))
            XCTAssertFalse(delta.record(removing: "B", inserting: "A"))
            XCTAssertFalse(delta.differs(length: original.utf16.count, text: original, from: original))
            XCTAssertTrue(delta.record(removing: "A", inserting: "B"))
        }
    }
}

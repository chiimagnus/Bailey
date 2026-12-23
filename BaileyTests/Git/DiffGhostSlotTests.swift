import AppKit
import XCTest
@testable import Bailey

@MainActor
final class DiffGhostSlotTests: XCTestCase {
    func testDeletedProjectionKeepsExactOldRangeAndPlainWidthText() throws {
        let original = "A\r\r\nB😀\u{2028}\tC\r\n\r\nlast\r"
        let core = DiffCore.compute(oldText: original, newText: "")
        let removed = DiffComputation.editing(core: core, revealedLines: nil, split: false).state.ghosts
        let real = try XCTUnwrap(removed.first)
        let shared = DiffDecorations.GhostBlock.Source(id: UUID(), text: original as NSString,
                                                       foreground: .systemPurple, emphasis: .systemRed)
        let result = DiffDecorations.GhostBlock.removed(real, source: shared)
        let expected = ["A\r", "B😀\u{2028}\tC", "", "last\r"]
        XCTAssertEqual(result.lineCount, expected.count)
        for (i, text) in expected.enumerated() {
            let range = try XCTUnwrap(result.sourceRange(at: i))
            XCTAssertTrue((original as NSString).substring(with: range).utf8.elementsEqual(text.utf8))
            let line = try XCTUnwrap(result.attributedLine(at: i))
            XCTAssertTrue(line.string.utf8.elementsEqual(text.utf8))
            if !text.isEmpty {
                XCTAssertEqual(line.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                               .systemPurple)
            }
        }
        XCTAssertTrue(result.widthSource().utf8.elementsEqual(expected.joined(separator: "\n").utf8))
        let trimmed = DiffEditGhostBlock.Line(sourceRange: real.lines[0].sourceRange,
                                              emphasis: [NSRange(location: 1, length: 2)])
        let one = DiffDecorations.GhostBlock.removed(
            .init(anchorLine: 2, firstOldLine: 1, lines: [trimmed]), source: shared)
        let marked = try XCTUnwrap(one.attributedLine(at: 0))
        XCTAssertEqual(marked.length, 2)
        XCTAssertEqual(marked.attribute(.backgroundColor, at: 1, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertNil(marked.attribute(.backgroundColor, at: 0, effectiveRange: nil))
        let filler = DiffDecorations.GhostBlock.filler(anchorLine: 1, count: 10_000)
        XCTAssertEqual(filler.lineCount, 10_000)
        XCTAssertNil(filler.sourceRange(at: 5_000))
        XCTAssertNil(filler.attributedLine(at: 5_000))
    }

    func testGhostViewportRepaintsReplacedOldSourceAndColorAtTheSameScreenRows() throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -920, y: -920, width: 430, height: 130),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { pane.retireNativeDocument(); window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .showAll)
        pane.setEditBufferText("survivor\n")
        let firstInk = NSColor(srgbRed: 0.94, green: 0.03, blue: 0.91, alpha: 1)
        let secondInk = NSColor(srgbRed: 0.03, green: 0.89, blue: 0.94, alpha: 1)
        func install(_ text: String, ink: NSColor, revision: UInt) {
            let ghost = DiffDecorations.GhostBlock.fixture(anchorLine: 0, firstOldLine: 1, lines: [text], foreground: ink)
            let state = DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: [])
            pane.setEditingFolds([], baseDecorations: .edit(state: state, lineCount: 1, ghostBlocks: [ghost]),
                                 revision: revision)
            pane.layoutSubtreeIfNeeded()
        }
        func colors(at x: CGFloat) throws -> (magenta: Int, cyan: Int) {
            pane.setScrollOffset(NSPoint(x: x, y: 0))
            pane.layoutSubtreeIfNeeded()
            XCTAssertEqual(pane.scrollView.contentView.bounds.minX, x, accuracy: 1)
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                .retagging(with: .sRGB))
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            var magenta = 0, cyan = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let ink = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if ink.redComponent > 0.72 && ink.blueComponent > 0.72 && ink.greenComponent < 0.25 { magenta += 1 }
                    if ink.greenComponent > 0.72 && ink.blueComponent > 0.72 && ink.redComponent < 0.25 { cyan += 1 }
                }
            }
            return (magenta, cyan)
        }
        install(String(repeating: "MMMM", count: 160), ink: firstInk, revision: 1)
        let firstHome = try colors(at: 0)
        XCTAssertGreaterThan(firstHome.magenta, 25)
        let first = try colors(at: 144)
        XCTAssertGreaterThan(first.magenta, 25)
        XCTAssertEqual(first.cyan, 0)
        install(String(repeating: "WWWW", count: 160), ink: secondInk, revision: 2)
        _ = try colors(at: 0)
        let replacement = try colors(at: 144)
        XCTAssertGreaterThan(replacement.cyan, 25)
        XCTAssertEqual(replacement.magenta, 0)
    }

    func testCaretRequestDuringFoldPublicationUsesTheNewRowGeometry() throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        pane.frame = NSRect(x: 0, y: 0, width: 480, height: 160)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        let source = "version = 1\ncurrent_task_id = \"P1-T13\"\n\n[[tasks]]\nid = \"P1-T1\"\n"
        pane.setEditBufferText(source)
        let state = DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: [])
        pane.setEditingFolds([], baseDecorations: .edit(state: state, lineCount: 5, ghostBlocks: []), revision: 1)
        pane.layoutSubtreeIfNeeded()
        let editor = pane.textView
        let layout = editor.nativeLayoutManager
        let offset = try XCTUnwrap(editor.liveGitOffset(forLine: 1))
        let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1),
                                              in: editor.nativeContentManager))
        let ghost = DiffDecorations.GhostBlock.fixture(anchorLine: 1, firstOldLine: 2,
                                                       lines: ["current_task_id = \"P1-T43\""])
        let fold = DiffEditFold(range: 3..<5,
                                separator: .init(baselineRange: 3..<5, direction: .both))
        pane.setEditingFolds([fold],
                             baseDecorations: .edit(state: state, lineCount: 5, ghostBlocks: [ghost]),
                             revision: 2)
        // TextKit can answer layout/lookups before SwiftUI lays out the pane.
        // Do not force a pane layout first: that used to hide the cached wrong type.
        layout.ensureLayout(for: range)
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        XCTAssertEqual(fragment.layoutFragmentFrame.minY, 2 * style.maximumLineHeight, accuracy: 0.5)
        XCTAssertEqual(editor.string, source)
    }

    func testDeletedRowsUseTheSameWidthPolicyAndReserveAllVisualLines() throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 640, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderBack(nil)
        defer { pane.retireNativeDocument(); window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let rowHeight = style.maximumLineHeight
        let source = "before\nafter\nlast"
        let removed = String(repeating: "deleted visible word ", count: 14)
        func install(_ text: String, revision: UInt) {
            let ghost = DiffDecorations.GhostBlock.fixture(anchorLine: 1, firstOldLine: 2, lines: [text])
            pane.setEditingFolds([], baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: 3, ghostBlocks: [ghost]), revision: revision)
            pane.layoutSubtreeIfNeeded()
        }
        func followingY() throws -> CGFloat {
            let editor = pane.textView
            let offset = try XCTUnwrap(editor.liveGitOffset(forLine: 1))
            let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1),
                                                  in: editor.nativeContentManager))
            editor.nativeLayoutManager.ensureLayout(for: range)
            return try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: range.location))
                .layoutFragmentFrame.minY + editor.textContainerInset.height
        }
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .compact, wrapLines: true)
        pane.setEditBufferText(source)
        install(removed, revision: 1)
        let firstY = try followingY()
        XCTAssertGreaterThan(firstY, 3 * rowHeight)
        XCTAssertEqual(pane.textView.string, source)
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        let secondLine = try ink(in: bitmap, pane: pane, x: pane.scrollView.frame.minX,
                                 y: (2 * rowHeight)..<(3 * rowHeight))
        XCTAssertGreaterThan(secondLine, 12, "The second deleted visual line must contain glyphs")
        window.setContentSize(NSSize(width: 430, height: 360))
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try followingY(), firstY)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .showAll, wrapLines: false)
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try XCTUnwrap(pane.textView.textContainer).size.width,
                             pane.scrollView.contentView.bounds.width)
        XCTAssertEqual(try followingY(), 2 * rowHeight, accuracy: 1)
        install(String(repeating: "deleted visible word ", count: 450), revision: 2)
        XCTAssertTrue(pane.textView.wrapsLines)
        XCTAssertFalse(pane.textView.truncatesLongLines)
        XCTAssertGreaterThan(try followingY(), 2 * rowHeight)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testUnifiedTOMLReplacementKeepsDeletedAndEditableGlyphsInSeparateRows() async throws {
        try await verifyReplacement(ending: "\n", appearance: .darkAqua)
        try await verifyReplacement(ending: "\r\n", appearance: .aqua)
    }

    private func verifyReplacement(ending: String, appearance: NSAppearance.Name) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "todo.toml"
        let file = root.appendingPathComponent(path)
        let source = (["version = 1", "current_task_id = \"P1-T43\"", "", "[[tasks]]",
                       "id = \"P1-T1\""] + (0..<36).map { "# context \($0)" } + [""])
            .joined(separator: ending)
        try Data(source.utf8).write(to: file)
        try git(["init", "-q"], at: root)
        try git(["add", path], at: root)
        try git(["-c", "user.name=Bailey Test", "-c", "user.email=test@example.test",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Baseline"], at: root)
        let domain = "bailey-ghost-slot-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = .unified
        let diff = DiffTab(repoRoot: root.path, path: path, source: .worktree, untracked: false,
                           origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: preferences)
        // Match the app appearance used to prepare old glyph colors, not
        // just the window appearance that paints their background.
        let previousAppearance = NSApp.appearance
        NSApp.appearance = NSAppearance(named: appearance)
        defer { NSApp.appearance = previousAppearance }
        let window = NSWindow(contentRect: .init(x: -900, y: -900, width: 640, height: 210),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close(); diff.retireContent() }
        try await wait { diff.canPresentNativeContent && !diff.isLoading }
        let surface = diff.mountNativeSurface()
        window.contentView = surface
        window.orderFront(nil)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { $0.mode == .edit && !$0.isHidden })
        let native = pane.textView
        let storage = try XCTUnwrap(native.textStorage)
        XCTAssertTrue(native.isEditable)
        let digit = NSRange(location: (source as NSString).range(of: "43").location, length: 1)

        func checkRows(_ phase: String) throws {
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            let rowHeight = try XCTUnwrap(native.defaultParagraphStyle).maximumLineHeight
            let ghost = try XCTUnwrap(pane.decorations.positionedGhosts.first { $0.block.anchorLine == 1 }, phase)
            let top = CGFloat(ghost.visibleStartRow) * rowHeight
            let bottom = top + CGFloat(ghost.block.lineCount) * rowHeight
            let rows = DiffRowGeometry.visibleRows(textView: native, decorations: pane.decorations)
            let replacement = try XCTUnwrap(rows.first { $0.index == 1 && !$0.isContinuation }, phase)
            let next = try XCTUnwrap(rows.first { $0.index == 2 && !$0.isContinuation }, phase)
            XCTAssertEqual(replacement.frame.minY, bottom, accuracy: 0.5, phase)
            XCTAssertEqual(next.frame.minY, replacement.frame.maxY, accuracy: 0.5, phase)
            let screen = native.firstRect(forCharacterRange: digit, actualRange: nil)
            let caret = native.convert(window.convertFromScreen(screen), from: nil)
            XCTAssertGreaterThan(caret.midY, bottom, phase)
            XCTAssertLessThan(caret.midY, next.frame.minY, phase)
            let y = pane.scrollOffset.y
            let textStart = pane.scrollView.frame.minX
            XCTAssertGreaterThan(try ink(in: bitmap, pane: pane, x: textStart, y: (bottom - y)..<(bottom - y + rowHeight)),
                                 12, "\(phase): editable glyphs must be drawn below the deleted row")
            let deletedInk = try ink(in: bitmap, pane: pane, x: textStart, y: (top - y)..<(bottom - y))
            if deletedInk <= 12, let png = bitmap.representation(using: .png, properties: [:]) {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "\(appearance.rawValue): \(phase)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            XCTAssertGreaterThan(deletedInk, 12, "\(appearance.rawValue), \(phase): deleted glyphs must still be drawn")
            XCTAssertTrue(pane.textView === native && pane.textView.textStorage === storage, phase)
        }

        func applyProjection(after revision: UInt) async throws {
            try await wait { diff.editPresentationRevision != revision }
            surface.render()
            // AppKit may query the current insertion point before the enclosing
            // view's layout pass. The requested paragraph must use the same
            // projection as the viewport once it is drawn.
            _ = native.firstRect(forCharacterRange: digit, actualRange: nil)
            surface.layoutSubtreeIfNeeded()
        }

        var revision = diff.editPresentationRevision
        native.setSelectedRange(digit)
        native.insertText("1", replacementRange: digit)
        native.breakUndoCoalescing()
        let edited = source.replacingOccurrences(of: "T43", with: "T13")
        XCTAssertEqual(Data(native.string.utf8), Data(edited.utf8))
        let selection = native.selectedRange()
        try await applyProjection(after: revision)
        try checkRows("first native edit")
        let old = try XCTUnwrap(diff.syntaxInput(.editOld))
        try await wait { surface.visibleSyntax.published(for: old)?.captures.isEmpty == false }
        try checkRows("after TOML syntax publication")
        XCTAssertEqual(native.selectedRange(), selection)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))

        let undo = try XCTUnwrap(native.undoManager)
        revision = diff.editPresentationRevision
        undo.undo()
        try await applyProjection(after: revision)
        XCTAssertEqual(Data(native.string.utf8), Data(source.utf8))
        XCTAssertNil(pane.decorations.ghostsByAnchor[1])

        let external = source.replacingOccurrences(of: "T43", with: "T23")
        revision = diff.editPresentationRevision
        try Data(external.utf8).write(to: file, options: .atomic)
        diff.reload()
        try await wait { !diff.isLoading && diff.newContent == external && diff.editDecorations.ghostsByAnchor[1] != nil }
        try await applyProjection(after: revision)
        try checkRows("external atomic reload")
        XCTAssertEqual(Data(native.string.utf8), Data(external.utf8))

        revision = diff.editPresentationRevision
        diff.setDiffStyle(.split)
        try await applyProjection(after: revision)
        XCTAssertTrue(pane.decorations.positionedGhosts.isEmpty)
        let left = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { $0.mode == .review && !$0.isHidden })
        let oldRow = try XCTUnwrap(DiffRowGeometry.visibleRows(textView: left.textView, decorations: left.decorations)
            .first { left.decorations.rows.indices.contains($0.index) && left.decorations.rows[$0.index].oldLine == 2 })
        let newRow = try XCTUnwrap(DiffRowGeometry.visibleRows(textView: native, decorations: pane.decorations)
            .first { $0.index == 1 && !$0.isContinuation })
        XCTAssertEqual(oldRow.frame.minY - left.scrollOffset.y, newRow.frame.minY - pane.scrollOffset.y, accuracy: 0.5)
        XCTAssertTrue(pane.textView === native && pane.textView.textStorage === storage)

        revision = diff.editPresentationRevision
        diff.setDiffStyle(.unified)
        try await applyProjection(after: revision)
        window.setContentSize(.init(width: 420, height: 150))
        surface.layoutSubtreeIfNeeded()
        window.contentView = nil
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        try checkRows("unified after resize and remount")
        XCTAssertEqual(try Data(contentsOf: file), Data(external.utf8))
    }

    func testFiveSourceFormatsKeepNativeFoldsAndGitRowsAlignedInBothLayouts() async throws {
        let settings = AppSettings.shared
        let previous = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = previous }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "-q"], at: root)
        let formats = ["toml", "html", "json", "swift", "md"]
        func source(for format: String, changed: Bool) -> String {
            let rows = (0..<180).compactMap { index -> String? in
                if changed && index == 165 { return nil }
                let value = [10, 58, 172].contains(index) ? "\(changed ? "after" : "before")\(index)"
                    : index == 12 ? String(repeating: "MiXeD", count: 180) : "retained\(index)"
                switch format {
                case "toml": return "line\(index) = \"\(value)\""
                case "html": return "<p id=\"line\(index)\">\(value)</p>"
                case "json": return "  \"line\(index)\": \"\(value)\"" + (index == 179 ? "" : ",")
                case "swift": return "let line\(index) = \"\(value)\""
                default: return "### Line \(index): \(value)"
                }
            }.joined(separator: "\n")
            return (format == "json" ? "{\n" + rows + "\n}" : rows) + "\n"
        }
        for format in formats {
            try Data(source(for: format, changed: false).utf8).write(to: root.appendingPathComponent("fixture.\(format)"))
        }
        try git(["add", "."], at: root)
        try git(["-c", "user.name=Bailey Test", "-c", "user.email=test@example.test",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Baseline"], at: root)
        for (format, mode) in formats.map({ ($0, EditorWrapMode.off) }) + [("md", .documents)] {
            settings.editorWrapMode = mode
            for layout in [DiffLayoutStyle.unified, .split] {
                do {
                    try await verifyFoldedFile(root: root, path: "fixture.\(format)", layout: layout,
                                               original: source(for: format, changed: false),
                                               changed: source(for: format, changed: true))
                } catch {
                    XCTFail("\(format) \(layout) \(mode): \(error)")
                }
            }
        }
    }

    private func verifyFoldedFile(root: URL, path: String, layout: DiffLayoutStyle,
                                  original: String, changed: String) async throws {
        let label = "\(path) \(layout) \(AppSettings.shared.editorWrapMode)"
        let file = root.appendingPathComponent(path)
        try Data(changed.utf8).write(to: file, options: .atomic)
        let domain = "bailey-folded-format-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = layout
        let diff = DiffTab(repoRoot: root.path, path: path, source: .worktree, untracked: false,
                           origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: preferences)
        diff.autoSaveSuspendedForClose = true
        defer { diff.retireContent() }
        try await wait { diff.display != nil && !diff.editFolds.isEmpty
            && (layout == .unified || diff.editableBaseline != nil) }
        let surface = diff.mountNativeSurface()
        let window = NSWindow(contentRect: .init(x: -940, y: -940, width: 830, height: 270),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = surface
        window.orderFront(nil)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let right = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && $0.mode == .edit }, label)
        let editor = right.textView
        let storage = try XCTUnwrap(editor.textStorage)
        let hidden = editor.editingFolds.reduce(0) { $0 + $1.range.count - 1 }
        XCTAssertGreaterThan(hidden, 100, label)

        func rows(_ pane: DiffCodePaneView) -> [DiffVisibleRow] {
            let clip = pane.scrollView.contentView.bounds
            return DiffRowGeometry.visibleRows(textView: pane.textView, decorations: pane.decorations)
                .filter { !$0.isContinuation && $0.frame.maxY > clip.minY && $0.frame.minY < clip.maxY }
        }

        func scroll(to y: CGFloat) {
            let clip = right.scrollView.contentView
            let bounds = CGRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)
            let expected = clip.constrainBoundsRect(bounds).origin
            clip.scroll(to: expected)
            right.scrollView.reflectScrolledClipView(clip)
        }

        let fold = try XCTUnwrap(editor.editingFolds.first, label)
        scroll(to: 0)
        let layoutPane = layout == .unified ? right : try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && $0.mode == .review }, label)
        let gutter = try XCTUnwrap(layoutPane.subviews.compactMap { $0 as? DiffGutterView }.first, label)
        let button = try XCTUnwrap((gutter.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
            .first { $0.accessibilityLabel() == DiffCollapsedRunLabel.expandAction(hiddenLines: fold.separator.hiddenLines) },
                                  label)
        let revision = diff.editPresentationRevision
        XCTAssertTrue(button.accessibilityPerformPress(), label)
        try await wait { diff.editPresentationRevision != revision }
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let remaining = editor.editingFolds.reduce(0) { $0 + $1.range.count - 1 }
        XCTAssertGreaterThan(remaining, 0, label)
        XCTAssertLessThan(remaining, hidden, label)
        XCTAssertEqual(Data(editor.string.utf8), Data(changed.utf8), label)

        let content = changed as NSString
        let token = content.range(of: "after172")
        let last = try XCTUnwrap(editor.liveGitLine(atUTF16: token.location), label)
        let originalToken = (original as NSString).range(of: "before172")
        let oldLine = DiffLineSplitter.lines(of: original).lines.firstIndex {
            NSLocationInRange(originalToken.location, $0.utf16Range)
        }.map { $0 + 1 }
        scroll(to: editor.frame.height)

        func bitmap(of pane: DiffCodePaneView) throws -> NSBitmapImageRep {
            window.displayIfNeeded()
            let result = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                .retagging(with: .sRGB), label)
            pane.cacheDisplay(in: pane.bounds, to: result)
            return result
        }

        func assertPaint(_ image: NSBitmapImageRep, of pane: DiffCodePaneView,
                         y: CGFloat, height: CGFloat, tint: NSColor) throws {
            XCTAssertGreaterThan(try ink(in: image, pane: pane, x: pane.scrollView.frame.minX,
                                         y: y..<(y + height)), 12, label)
            let scale = CGFloat(image.pixelsWide) / pane.bounds.width
            let sampleY = Int((y + height / 2) * scale)
            XCTAssertTrue((0..<image.pixelsHigh).contains(sampleY), label)
            var sample = [Int](repeating: 0, count: image.samplesPerPixel)
            image.getPixel(&sample, atX: image.pixelsWide - Int(54 * scale), y: sampleY)
            let maximum = CGFloat((1 << image.bitsPerSample) - 1)
            let expected = try XCTUnwrap(tint.usingColorSpace(.sRGB), label)
            for (channel, component) in [expected.redComponent, expected.greenComponent, expected.blueComponent].enumerated() {
                XCTAssertEqual(CGFloat(sample[channel]) / maximum, component, accuracy: 0.04, label)
            }
        }

        func verifyVisibleChange(style: DiffLayoutStyle) throws {
            let current = try XCTUnwrap(rows(right).first { $0.index == last }, label)
            XCTAssertEqual(right.decorations.rows[last].newLine, last + 1, label)
            XCTAssertEqual(right.decorations.rows[last].kind, .added, label)
            let rowHeight = try XCTUnwrap(editor.defaultParagraphStyle).maximumLineHeight
            let y = current.frame.minY - right.scrollOffset.y
            let caret = editor.convert(window.convertFromScreen(
                editor.firstRect(forCharacterRange: token, actualRange: nil)
            ), from: nil)
            XCTAssertTrue((current.frame.minY..<current.frame.maxY).contains(caret.midY), label)
            let dark = right.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let scheme = DiffColorScheme.current(dark: dark)
            let rightImage = try bitmap(of: right)
            try assertPaint(rightImage, of: right, y: y, height: rowHeight, tint: scheme.addedRow)
            if style == .unified {
                let ghost = try XCTUnwrap(right.decorations.positionedGhosts.first { $0.block.anchorLine == last }, label)
                XCTAssertEqual(ghost.block.firstOldLine, oldLine, label)
                let ghostTop = try XCTUnwrap(editor.ghostStartY?(ghost), label)
                let start = ghost.visibleStartRow
                let ghostHeight = CGFloat(editor.virtualRowExpansion.count(in: start..<(start + ghost.block.lineCount))) * rowHeight
                XCTAssertEqual(ghostTop + ghostHeight, current.frame.minY, accuracy: 0.5, label)
                if !editor.wrapsAtViewport {
                    XCTAssertEqual(CGFloat(start + ghost.block.lineCount) * rowHeight,
                                   current.frame.minY, accuracy: 0.5, label)
                }
                try assertPaint(rightImage, of: right, y: y - rowHeight,
                                height: rowHeight, tint: scheme.removedRow)
            } else {
                let left = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
                    .first { !$0.isHidden && $0.mode == .review }, label)
                let deleted = try XCTUnwrap(rows(left).first {
                    left.decorations.rows.indices.contains($0.index)
                        && left.decorations.rows[$0.index].oldLine == oldLine
                }, label)
                XCTAssertEqual(left.decorations.rows[deleted.index].kind, .removed, label)
                let leftY = deleted.frame.minY - left.scrollOffset.y
                XCTAssertEqual(leftY, y, accuracy: 0.5, label)
                try assertPaint(bitmap(of: left), of: left, y: leftY, height: deleted.frame.height,
                                tint: scheme.removedRow)
            }
        }
        try verifyVisibleChange(style: layout)
        let next = layout == .unified ? DiffLayoutStyle.split : .unified
        let beforeSwitch = diff.editPresentationRevision
        diff.setDiffStyle(next)
        try await wait { diff.editPresentationRevision != beforeSwitch
            && (next == .unified || diff.editableBaseline != nil) }
        surface.render()
        surface.layoutSubtreeIfNeeded()
        if editor.wrapsAtViewport { scroll(to: editor.frame.height) }
        try verifyVisibleChange(style: next)
        XCTAssertTrue(editor.textStorage === storage, label)
        XCTAssertEqual(editor.editingFolds.reduce(0) { $0 + $1.range.count - 1 }, remaining, label)

        editor.setSelectedRange(token)
        let replacement = "saved172"
        editor.insertText(replacement, replacementRange: token)
        let edited = content.replacingCharacters(in: token, with: replacement)
        await diff.save()
        XCTAssertNil(diff.saveError, label)
        XCTAssertEqual(try Data(contentsOf: file), Data(edited.utf8), label)
        print("DIFF_FOLDED_FORMAT \(label) hidden=\(hidden)->\(remaining) savedUTF8=\(edited.utf8.count)")
    }

    private func git(_ args: [String], at root: URL) throws {
        let result = GitCommandExecution.run(args, in: root.path)
        guard result.status == 0 else { throw NSError(domain: result.stderr, code: Int(result.status)) }
    }

    private func ink(in bitmap: NSBitmapImageRep, pane: DiffCodePaneView, x: CGFloat,
                     y: Range<CGFloat>) throws -> Int {
        let scale = CGFloat(bitmap.pixelsWide) / pane.bounds.width
        let sample = min(bitmap.pixelsWide - Int(24 * scale), Int((x + 310) * scale))
        let firstRow = max(0, Int((y.lowerBound + 2) * scale))
        let lastRow = min(bitmap.pixelsHigh, Int((y.upperBound - 2) * scale))
        guard firstRow < lastRow else { return 0 }
        var count = 0
        for py in firstRow..<lastRow {
            let paper = try XCTUnwrap(bitmap.colorAt(x: sample, y: py)?.usingColorSpace(.sRGB))
            for px in Int((x + 8) * scale)..<Int((x + 130) * scale) {
                let pixel = try XCTUnwrap(bitmap.colorAt(x: px, y: py)?.usingColorSpace(.sRGB))
                if max(abs(pixel.redComponent - paper.redComponent),
                       abs(pixel.greenComponent - paper.greenComponent),
                       abs(pixel.blueComponent - paper.blueComponent)) > 0.22 {
                    count += 1
                }
            }
        }
        return count
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try XCTUnwrap(predicate() ? true : nil, "The expected Git projection was not published")
    }
}


extension DiffDecorations.GhostBlock {
    static func fixture(anchorLine: Int, firstOldLine: Int, lines: [String], foreground: NSColor = .textColor) -> Self {
        var offset = 0
        let ranges = lines.map { line in
            let length = line.utf16.count
            let item = DiffEditGhostBlock.Line(sourceRange: NSRange(location: offset, length: length), emphasis: [])
            offset += length + 1
            return item
        }
        return .removed(.init(anchorLine: anchorLine, firstOldLine: firstOldLine, lines: ranges),
                        source: .init(id: UUID(), text: lines.joined(separator: "\n") as NSString,
                                      foreground: foreground, emphasis: .systemRed))
    }

    static func fixture(_ blocks: [DiffEditGhostBlock], original: String) -> [Self] {
        let source = Source(id: UUID(), text: original as NSString, foreground: .textColor, emphasis: .systemRed)
        return blocks.map { .removed($0, source: source) }
    }
}

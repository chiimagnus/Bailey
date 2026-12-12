import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class SwiftMarkdownLayoutTests: XCTestCase {
    private func visibleRenderingWindow(width: CGFloat, height: CGFloat) throws -> NSWindow {
        let screen = try XCTUnwrap(NSScreen.main?.visibleFrame,
                                   "SwiftUI glyph layout requires a visible display")
        return NSWindow(contentRect: NSRect(x: screen.minX + 24, y: screen.minY + 24,
                                            width: width, height: height),
                        styleMask: [.titled], backing: .buffered, defer: false)
    }

    private func readerGeometry(_ scroll: NSScrollView, host: NSView, window: NSWindow) -> String {
        func bridgeCount(_ view: NSView) -> Int {
            let own = String(describing: type(of: view)).contains("MarkdownReaderClipView") ? 1 : 0
            return own + view.subviews.reduce(0) { $0 + bridgeCount($1) }
        }
        return "clip=\(scroll.contentView.bounds), document=\(scroll.documentView?.frame ?? .zero), "
            + "host=\(host.bounds), visible=\(window.isVisible), key=\(window.isKeyWindow), "
            + "scale=\(window.screen?.backingScaleFactor ?? 0), "
            + "scrollStyle=\(scroll.scrollerStyle.rawValue), preferred=\(NSScroller.preferredScrollerStyle.rawValue), "
            + "bridges=\(bridgeCount(host))"
    }

    func testFindMenuTargetsMountedMarkdownAndNavigatesWithoutEditing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Markdown-Find-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("find.md")
        let needle = "Visible & 中文 🧪"
        let filler = (0..<80).map { "Ordinary paragraph \($0)" }.joined(separator: "\n\n")
        let source = "# Before\n\n**Visible** &amp; 中文 🧪\n\n" + filler + "\n\nVisible &amp; 中文 🧪\n\n[link](invisible-target)"
        try Data(source.utf8).write(to: path)
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(path.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected Markdown file") }
        try await file.waitForText()
        XCTAssertTrue(manager.canFind)
        project.setFilePreviewMode(.preview, for: tab)
        XCTAssertFalse(manager.canFind)
        manager.showFind()
        XCTAssertFalse(file.textFind.isPresented)
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 500, height: 320),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path)))
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !condition() {
                if ContinuousClock.now >= deadline { XCTFail("Timed out waiting for reader find: fileRevision=\(file.textPreviewRequestID), snapshot=\(file.currentMarkdownSnapshot?.request ?? "none"), query=\(file.markdownFind?.query ?? "none"), textLength=\(file.text.utf16.count), current=\(String(describing: file.markdownFind?.current))", line: line); throw CancellationError() }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        try await wait { manager.canFind && file.markdownFind?.window === window }
        let find = try XCTUnwrap(file.markdownFind)
        let scroll = try XCTUnwrap(scrollViews(host).first)
        manager.showFind()
        XCTAssertTrue(find.isPresented)
        XCTAssertFalse(file.textFind.isPresented)
        find.query = needle
        func request(_ find: MarkdownReaderFind) -> MarkdownReaderFind.Request {
            .init(revision: file.currentMarkdownSnapshot?.request ?? "", query: find.query,
                  expanded: file.markdownDetailsState.expanded,
                  collapsed: file.markdownCollapsedHeadings)
        }
        try await wait { find.result(for: request(find))?.count == 2 }
        let firstOffset = (source as NSString).range(of: "Visible").location
        XCTAssertEqual(find.result(for: request(find))?.location(at: 0)?.sourceOffset, firstOffset)
        find.navigate(forward: true, request: request(find))
        try await wait { find.current == 1 && scroll.contentView.bounds.minY > 500 }
        find.navigate(forward: true, request: request(find))
        try await wait { find.current == 0 && scroll.contentView.bounds.minY < 100 }
        find.navigate(forward: false, request: request(find))
        try await wait { find.current == 1 && scroll.contentView.bounds.minY > 500 }
        find.query = "invisible-target"
        try await wait { find.result(for: request(find))?.count == 0 }
        find.query = ""
        XCTAssertNil(find.result(for: request(find)))
        find.dismiss()
        XCTAssertFalse(find.isPresented)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
        project.setFilePreviewMode(.sideBySide, for: tab)
        host.rootView = AnyView(HStack(spacing: 0) {
            FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path)
            FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path, rendersOnlyPreview: true)
        })
        try await wait { file.textView?.window === window && file.markdownFind?.window === window }
        let companion = try XCTUnwrap(file.markdownFind)
        project.selectPanel(.tab(tab.id))
        manager.showFind()
        try await wait { file.textFind.isPresented }
        XCTAssertFalse(companion.isPresented)
        project.selectPanel(.filePreview(tab.id))
        XCTAssertTrue(manager.canFind)
        manager.showFind()
        XCTAssertTrue(companion.isPresented)
        companion.query = needle
        try await wait { companion.result(for: request(companion))?.count == 2 }
        XCTAssertNotEqual(file.textFind.query, companion.query)
        // Native editing changes the accepted preview version, not the query owner.
        let editor = try XCTUnwrap(file.textView)
        file.autoSaveSuspendedForClose = true
        let insertion = "\n\nVisible &amp; 中文 🧪"
        editor.breakUndoCoalescing()
        editor.insertText(insertion, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertEqual(editor.string, source + insertion)
        try await wait { companion.result(for: request(companion))?.count == 3 }
        let edited = editor.string
        let caret = editor.selectedRange()
        companion.navigate(forward: true, request: request(companion))
        XCTAssertEqual(editor.selectedRange(), caret)
        XCTAssertEqual(editor.string, edited)
        editor.undoManager?.undo()
        try await wait { editor.string == source && companion.result(for: request(companion))?.count == 2 }
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
        project.close(tab)
        host.rootView = AnyView(EmptyView())
        try await wait { file.markdownFind == nil }
        XCTAssertFalse(companion.isPresented)
    }

    func testMarkdownFindNativeFieldEditorCompositionIsIndependentAcrossWindows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Markdown-Find-Windows-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let application = WorkspaceApplication()
        let sources = ["中文 needle 中文", "Independent needle"]
        var managers: [WorkspaceWindowModel] = []
        var windows: [NSWindow] = []
        var files: [FileTab] = []
        var paths: [URL] = []
        defer {
            for (window, manager) in zip(windows, managers) {
                window.contentView = nil
                window.close()
                manager.windowClosed()
            }
        }
        func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while true {
                for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
                if condition() { return }
                guard ContinuousClock.now < deadline else {
                    XCTFail("Native reader find did not settle", line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        for (index, source) in sources.enumerated() {
            let directory = root.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("find.md")
            try Data(source.utf8).write(to: path)
            let manager = application.makeWindow()
            manager.addLocalFolders([directory])
            manager.openFile(path.path)
            let project = try XCTUnwrap(manager.selectedProject)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else { return XCTFail("Expected file") }
            try await file.waitForText()
            project.setFilePreviewMode(.preview, for: tab)
            let window = try visibleRenderingWindow(width: 550, height: 320)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false }, resourceDirectory: directory.path))
            manager.attach(to: window)
            managers.append(manager)
            windows.append(window)
            files.append(file)
            paths.append(path)
            window.orderFront(nil)
            try await wait { manager.canFind && file.markdownFind?.window === window }
        }
        let first = try XCTUnwrap(files[0].markdownFind)
        let second = try XCTUnwrap(files[1].markdownFind)
        XCTAssertFalse(first === second)
        func result(_ index: Int) -> Int? {
            let file = files[index]
            guard let find = file.markdownFind else { return nil }
            let request = MarkdownReaderFind.Request(revision: file.textPreviewRequestID,
                                                     query: find.query, expanded: [:], collapsed: [])
            return find.result(for: request)?.count
        }
        windows[0].makeKeyAndOrderFront(nil)
        managers[0].showFind()
        XCTAssertFalse(second.isPresented)
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, !field.isHiddenOrHasHiddenAncestor { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        try await wait { windows[0].contentView.flatMap(field(in:)) != nil }
        let input = try XCTUnwrap(windows[0].contentView.flatMap(field(in:)))
        input.selectText(nil)
        let editor = try XCTUnwrap(windows[0].firstResponder as? NSTextView)
        XCTAssertTrue(editor.isFieldEditor)
        editor.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(editor.hasMarkedText())
        try await wait { first.query == "中文" && result(0) == 2 }
        windows[1].makeKeyAndOrderFront(nil)
        managers[1].showFind()
        second.query = "needle"
        try await wait { result(1) == 1 }
        XCTAssertEqual(first.query, "中文")
        XCTAssertEqual(result(0), 2)
        first.dismiss()
        XCTAssertTrue(second.isPresented)
        XCTAssertEqual(second.query, "needle")
        XCTAssertEqual(result(1), 1)
        for (index, file) in files.enumerated() {
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: paths[index]), Data(sources[index].utf8))
        }
    }

    func testFindKeepsMountedFailureMatchesWhileNavigatingAcrossLongDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Markdown-Find-Scroll-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("find.md")
        let filler = (0..<500).map { "Ordinary paragraph \($0)" }.joined(separator: "\n\n")
        let source = "![needle](missing.svg)\n\n" + filler + "\n\n## Tail\n\nneedle"
        try Data(source.utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertTrue(file.setFilePreview(true))
        let window = try visibleRenderingWindow(width: 560, height: 320)
        window.isReleasedWhenClosed = false
        var reports: [MarkdownFindFallback] = []
        let host = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path)
            .onPreferenceChange(MarkdownFindFallbackPreference.self) { reports = $0 })
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close(); file.retireContent() }
        func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while true {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                guard ContinuousClock.now < deadline else {
                    XCTFail("Long reader find did not settle", line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        func hasFindField(_ view: NSView) -> Bool {
            if let field = view as? NSTextField, field.isEditable, !field.isHiddenOrHasHiddenAncestor { return true }
            return view.subviews.contains { hasFindField($0) }
        }
        try await wait { file.currentMarkdownSnapshot != nil && file.markdownFind?.window === window }
        let find = try XCTUnwrap(file.markdownFind)
        let document = try XCTUnwrap(file.currentMarkdownSnapshot?.document)
        let image = try XCTUnwrap(document.blocks.compactMap { block -> NSRange? in
            if case .image(_, _, let source) = block.content { return source }
            return nil
        }.first)
        let scroll = try XCTUnwrap(scrollViews(host).first)
        let request = MarkdownReaderFind.Request(revision: file.textPreviewRequestID, query: "needle",
                                                 expanded: [:], collapsed: [],
                                                 fallbacks: [image: "needle"])
        // Learn the actual failed resource while Find is closed, then leave its viewport.
        try await wait {
            reports.contains { $0.source == image && $0.revision == file.textPreviewRequestID && $0.text == "needle" }
        }
        XCTAssertFalse(find.isPresented)
        file.pendingMarkdownFragment = .snapshot("tail")
        try await wait { scroll.contentView.bounds.minY > 5_000 }
        find.present()
        try await wait { hasFindField(host) }
        XCTAssertTrue(find.isPresented)
        XCTAssertTrue(find.query.isEmpty)
        XCTAssertNil(find.result(for: request))
        find.query = "needle"
        try await wait { find.result(for: request)?.count == 2 && scroll.contentView.bounds.minY < 100 }
        find.navigate(forward: true, request: request)
        try await wait { scroll.contentView.bounds.minY > 5_000 }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(find.result(for: request)?.count, 2, "Scrolling alone must not change known resource fallback matches")
        }
        XCTAssertEqual(find.current, 1)
        find.navigate(forward: true, request: request)
        try await wait { find.current == 0 && scroll.contentView.bounds.minY < 100 }
        XCTAssertEqual(find.result(for: request)?.count, 2)
        find.dismiss()
        XCTAssertFalse(find.isPresented)
        XCTAssertEqual(find.query, "needle")
        XCTAssertNil(find.result(for: request))
        try await wait { !hasFindField(host) }
        find.present()
        try await wait { find.query == "needle" && find.result(for: request)?.count == 2 }
        find.query = ""
        XCTAssertTrue(find.isPresented)
        XCTAssertNil(find.result(for: request))
        XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
    }

    func testFormulaFallbackReportFollowsActualLayoutAcrossSameMountedView() async throws {
        let window = try visibleRenderingWindow(width: 460, height: 180)
        window.isReleasedWhenClosed = false
        let source = NSRange(location: 0, length: 32)
        var reports: [MarkdownFindFallback] = []
        func view(_ latex: String) -> some View {
            MarkdownFormulaView(latex: latex, display: true, source: source)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.markdownFindRevision, latex)
                .onPreferenceChange(MarkdownFindFallbackPreference.self) { reports = $0 }
        }
        let host = NSHostingView(rootView: view("x^2"))
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        for (latex, failure) in [("x^2", false), ("y^2", false), ("\\unknowncommand", true),
                                 ("\\frac{", true), ("z^2", false), ("\\unknowncommand", true)] {
            host.rootView = view(latex)
            let deadline = ContinuousClock.now + .seconds(3)
            let expected = failure ? "$$\n\(latex)\n$$" : nil
            while reports.first?.revision != latex || reports.first?.source != source || reports.first?.text != expected {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                guard ContinuousClock.now < deadline else {
                    XCTFail("Expected actual formula outcome for \(latex): \(reports)")
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(reports.first?.revision, latex)
            XCTAssertEqual(reports.first?.text, expected)
        }
    }


    func testTrailingEquationLabelsKeepNativeMathAndOriginalFallback() async throws {
        // Exact TeX from the reported Eq. 2–4 (no surrounding research text).
        let formulas = [
            #"D_{FT}=\frac{1}{S_w}\cdot\eta\cdot\left(\frac{\sum w_k A^\prime_k}{\sum w_k A_k}-1\right)"#,
            #"F_d=\frac{E\varepsilon(\sigma_1-\alpha\sigma_3)}{\sigma_1-2\mu\sigma_3}-\beta-a\ln\left(\frac{\dot{\varepsilon}}{\dot{\varepsilon}_0}\right)-\frac{b\left(\frac{\dot{\varepsilon}}{\dot{\varepsilon}_s}\right)^n}{\left(\frac{\dot{\varepsilon}}{\dot{\varepsilon}_s}\right)^n+1}"#,
            #"D_i=\begin{cases}1-\exp\left[-\left(\frac{F_d}{F_0}\right)^m\right],&F_d\geq0\\0,&F_d<0\end{cases}"#,
        ]
        let window = try visibleRenderingWindow(width: 400, height: 300)
        window.isReleasedWhenClosed = false
        var reports: [MarkdownFindFallback] = []
        func view(_ latex: String, source: NSRange, display: Bool) -> some View {
            MarkdownFormulaView(latex: latex, display: display, source: source)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.markdownFindRevision, latex)
                .onPreferenceChange(MarkdownFindFallbackPreference.self) { reports = $0 }
        }
        let host = NSHostingView(rootView: view("x", source: .init(location: 0, length: 1), display: true))
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }

        func verify(_ latex: String, display: Bool = true, renders: Bool) async throws {
            let delimiters = display ? "$$\n\(latex)\n$$" : "$\(latex)$"
            let text = display ? "🧪 intro\n\n\(delimiters)\n\nneighbor prose" : delimiters
            let source = (text as NSString).range(of: delimiters)
            if display {
                let document = try await MarkdownDocument.parse(text)
                XCTAssertTrue(document.blocks.contains { block in
                    if case .mathBlock(let actual, let originalRange) = block.content {
                        return actual == latex && originalRange == source
                    }
                    return false
                }, "Markdown must identify the original full formula before the renderer: \(latex)")
            }
            host.rootView = view(latex, source: source, display: display)
            let deadline = ContinuousClock.now + .seconds(3)
            while reports.first?.revision != latex || reports.first?.source != source {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                guard ContinuousClock.now < deadline else {
                    XCTFail("Formula size decision did not publish for \(latex)")
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(reports.first?.text, renders ? nil : delimiters, "LaTeX: \(latex)")
        }

        for (index, formula) in formulas.enumerated() {
            try await verify(formula, renders: true)
            try await verify(formula + #"\tag{"# + String(index + 2) + "}", renders: true)
        }
        try await verify(#"\alpha=(1+\sin\varphi)/(1-\sin\varphi)"#, display: false, renders: true)
        try await verify(#"x^2\tag{2}"#, display: false, renders: false)
        try await verify(#"\unknowncommand\tag{2}"#, renders: false)
        try await verify(#"x^2\tag{}"#, renders: false)
        try await verify(#"x^2\tag{1}\tag{2}"#, renders: false)
    }

    func testFindTracksRenderedNestedDiagramsAndFormulaAcrossLiveSourceChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Markdown-Find-Render-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("find.md")
        let broken = "invalid diagramneedle"
        let valid = "flowchart TD\nA[diagramneedle] --> B[Done]"
        func source(diagram: String, latex: String) -> String {
            func fenced(_ prefix: String, _ continuation: String) -> String {
                prefix + "~~~mermaid\n" + diagram.components(separatedBy: "\n").map {
                    continuation + $0
                }.joined(separator: "\n") + "\n" + continuation + "~~~"
            }
            return ["# Diagram One", fenced("", ""), "# Diagram Two", fenced("> ", "> "),
                    "# Diagram Three", fenced("- ", "  "), "# Diagram Four",
                    "<details open><summary>Summary</summary>\n\n" + fenced("", "") + "\n\n</details>",
                    "# Formula", "~~~math\n" + latex + "\n~~~", "Plain text"].joined(separator: "\n\n")
        }
        let original = source(diagram: broken, latex: "\\unknowncommand")
        let recovered = source(diagram: valid, latex: "x^2+y^2")
        try Data(original.utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertTrue(file.setFilePreview(true))
        file.autoSaveSuspendedForClose = true
        var reports: [MarkdownFindFallback] = []
        let window = try visibleRenderingWindow(width: 740, height: 850)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path)
            .onPreferenceChange(MarkdownFindFallbackPreference.self) { reports = $0 })
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close(); file.retireContent() }
        func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            while true {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                guard ContinuousClock.now < deadline else {
                    XCTFail("Render find did not settle: \(reports), query=\(file.markdownFind?.query ?? "")", line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await wait { file.currentMarkdownSnapshot != nil && file.markdownFind?.window === window }
        let find = try XCTUnwrap(file.markdownFind)
        let formulaFallback = "$$\n\\unknowncommand\n$$"
        // Independently derive ranges from each actual fenced source token.
        func diagramRanges(in text: String, diagram: String) -> [NSRange] {
            let raw = text as NSString
            let openings = ["", "> ", "  "].map { prefix in
                "~~~mermaid\n" + diagram.components(separatedBy: "\n").map { prefix + $0 }.joined(separator: "\n") + "\n" + prefix + "~~~"
            }
            return openings.map { raw.range(of: $0) } + [raw.range(of: openings[0], options: .backwards)]
        }
        let ranges = diagramRanges(in: original, diagram: broken)
        let recoveredRanges = diagramRanges(in: recovered, diagram: valid)
        XCTAssertEqual(Set(ranges).count, 4)
        XCTAssertEqual(Set(recoveredRanges).count, 4)
        let formula = (original as NSString).range(of: "~~~math\n\\unknowncommand\n~~~")
        let recoveredFormula = (recovered as NSString).range(of: "~~~math\nx^2+y^2\n~~~")
        // Resource views are lazy. Observe actual outcomes by navigating the reader to
        // each section instead of requiring all five views to be mounted at once.
        let anchors = ["diagram-one", "diagram-two", "diagram-three", "diagram-four", "formula"]
        func visit(_ ranges: [NSRange], expected: (NSRange) -> String?) async throws {
            try await wait { file.currentMarkdownSnapshot != nil }
            for (anchor, range) in zip(anchors, ranges) {
                XCTAssertNotEqual(range.location, NSNotFound)
                file.pendingMarkdownFragment = .snapshot(anchor)
                try await wait {
                    file.pendingMarkdownFragment == nil && reports.contains {
                        $0.revision == file.textPreviewRequestID && $0.source == range && $0.text == expected(range)
                    }
                }
            }
        }
        var fallbacks = Dictionary(uniqueKeysWithValues: ranges.map { ($0, broken + "\n") })
        fallbacks[formula] = formulaFallback
        func request(_ fallbacks: [NSRange: String]) -> MarkdownReaderFind.Request {
            .init(revision: file.textPreviewRequestID, query: find.query,
                  expanded: file.markdownDetailsState.expanded, collapsed: file.markdownCollapsedHeadings,
                  fallbacks: fallbacks)
        }
        find.present()
        find.query = "diagramneedle"
        try await visit(ranges + [formula]) { fallbacks[$0] }
        try await wait { find.result(for: request(fallbacks))?.count == 4 }
        let match = try XCTUnwrap(find.result(for: request(fallbacks)))
        XCTAssertEqual((0..<match.count).flatMap { match.sourceRanges(at: $0) }, ranges)
        find.query = "unknowncommand"
        try await wait { find.result(for: request(fallbacks))?.count == 1 }
        XCTAssertEqual(find.result(for: request(fallbacks))?.sourceRanges(at: 0), [formula])
        find.query = "diagramneedle"
        try await wait { find.result(for: request(fallbacks))?.count == 4 }
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 0, length: original.utf16.count), with: recovered)
        try await wait {
            file.currentMarkdownSnapshot != nil && find.result(for: request([:]))?.count == 0
        }
        // A zero count alone could still be loading; require actual resolved successes.
        try await visit(recoveredRanges + [recoveredFormula]) { _ in nil }
        XCTAssertEqual(file.text, recovered)
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 0, length: recovered.utf16.count), with: original)
        try await visit(ranges + [formula]) { fallbacks[$0] }
        try await wait { find.result(for: request(fallbacks))?.count == 4 }
        find.query = "unknowncommand"
        try await wait { find.result(for: request(fallbacks))?.count == 1 }
        XCTAssertEqual(find.result(for: request(fallbacks))?.sourceRanges(at: 0), [formula])
        try await wait { !file.isDirty }
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))
    }

    func testFindTracksActualImageFailureRecoveryAndDisclosureWithoutChangingBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Markdown-Find-Assets-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("find.md")
        let asset = root.appendingPathComponent("asset.svg")
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"90\" height=\"36\"><rect width=\"90\" height=\"36\" fill=\"#ff00ff\"/></svg>".utf8)
        let source = "needle\n\n![needle needle](asset.svg)\n\n# Section\n\nneedle\n\n<details><summary>Summary</summary><p>needle</p></details>"
        try Data(source.utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertTrue(file.setFilePreview(true))
        let window = try visibleRenderingWindow(width: 650, height: 500)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close(); file.retireContent() }
        func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while true {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                if ContinuousClock.now >= deadline { XCTFail("Timed out awaiting actual resource or find state: query=\(file.markdownFind?.query ?? "none"), current=\(String(describing: file.markdownFind?.current)), assetRevision=\(file.previewAssetRevision), folded=\(file.markdownCollapsedHeadings.count), expanded=\(file.markdownDetailsState.expanded)", line: line); throw CancellationError() }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await wait { file.currentMarkdownSnapshot != nil && file.markdownFind?.window === window }
        let document = try XCTUnwrap(file.currentMarkdownSnapshot?.document)
        let find = try XCTUnwrap(file.markdownFind)
        let image = try XCTUnwrap(document.blocks.compactMap { block -> NSRange? in
            if case .image(_, _, let source) = block.content { return source }
            return nil
        }.first)
        let heading = try XCTUnwrap(document.headingOutline.first)
        let detail = try XCTUnwrap(document.detailIdentities.first)
        func request(failed: Bool) -> MarkdownReaderFind.Request {
            .init(revision: file.textPreviewRequestID, query: find.query,
                  expanded: file.markdownDetailsState.expanded, collapsed: file.markdownCollapsedHeadings,
                  fallbacks: failed ? [image: "needle needle"] : [:])
        }
        func imageIsDrawn() -> Bool {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var pixels = 0
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          min(color.redComponent, color.blueComponent) > 0.6,
                          min(color.redComponent, color.blueComponent) - color.greenComponent > 0.35 else { continue }
                    pixels += 1
                    if pixels >= 24 { return true }
                }
            }
            return false
        }
        find.present()
        find.query = "needle"
        try await wait { find.result(for: request(failed: true))?.count == 4 }
        XCTAssertFalse(imageIsDrawn())
        // A real failed attachment, not an injected fallback, supplies both matches.
        find.navigate(forward: true, request: request(failed: true))
        let first = try XCTUnwrap(find.result(for: request(failed: true))?.presentation(at: find.current))
        XCTAssertEqual(first.range.location, 0)
        find.navigate(forward: true, request: request(failed: true))
        XCTAssertEqual(find.result(for: request(failed: true))?.presentation(at: find.current)?.range.location, 7)
        try svg.write(to: asset, options: .atomic)
        file.refreshPreviewAssets()
        try await wait { find.result(for: request(failed: false))?.count == 2 }
        XCTAssertNil(find.result(for: request(failed: true)))
        if find.current != 0 { find.navigate(forward: true, request: request(failed: false)) }
        let actual = try await file.previewResource(in: root.path).picture(try XCTUnwrap(URL(string: "asset.svg")))
        XCTAssertEqual(actual.pointSize, CGSize(width: 90, height: 36))
        do { try await wait { imageIsDrawn() } } catch {
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) {
                    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
                    attachment.name = "FindAssetRecovery"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
            throw error
        }
        file.markdownDetailsState.toggle(detail, initiallyOpen: false)
        try await wait { find.result(for: request(failed: false))?.count == 3 }
        file.markdownCollapsedHeadings.insert(heading.identity)
        try await wait { find.result(for: request(failed: false))?.count == 1 }
        file.markdownCollapsedHeadings.remove(heading.identity)
        try await wait { find.result(for: request(failed: false))?.count == 3 }
        try FileManager.default.removeItem(at: asset)
        file.refreshPreviewAssets()
        try await wait { !imageIsDrawn() && find.result(for: request(failed: true))?.count == 5 }
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
        find.dismiss()
        XCTAssertNil(find.result(for: request(failed: true)))
    }

    func testCodeBlockLayoutDoesNotDrawItsTerminatingLineEndingAsAnExtraRow() async throws {
        let code = "make build\nmake test\nmake run"
        let cases: [(markdown: String, visible: String)] = [
            ("```\n" + code + "\n```", code),
            ("```sh\n" + code + "\n```", code),
            ("```unknown-language\n" + code + "\n```", code),
            ("~~~\n" + code + "\n\n~~~", code + "\n"),
            ("```\n\n" + code + "\n```", "\n" + code),
            ("```\n" + code, code),
            ("    make build\n    make test\n    make run\n", code),
            ("```\n    中文 🧪  \n\nnext\n```", "    中文 🧪  \n\nnext"),
            ("```\n```", ""),
        ]
        for (markdown, visible) in cases {
            for ending in ["\n", "\r\n", "\r"] {
                let source = markdown.replacingOccurrences(of: "\n", with: ending)
                let document = try await MarkdownDocument.parse(source)
                guard case .code(let parsed, let language, let runs) = document.blocks.first?.content else {
                    XCTFail("Expected parsed code block: \(source.debugDescription)")
                    continue
                }
                let rendered = NSHostingView(rootView: MarkdownCodeText(
                    source: parsed, language: language, sourceRuns: runs
                ))
                let expected = NSHostingView(rootView: Text(verbatim: visible)
                    .font(.system(size: 13.6, design: .monospaced)).lineSpacing(3))
                XCTAssertEqual(rendered.rootView.source, visible)
                XCTAssertEqual(rendered.rootView.sourceRuns,
                               runs.filter { NSMaxRange($0.displayed) <= visible.utf16.count })
                XCTAssertEqual(parsed, visible.isEmpty ? "" : visible + "\n",
                               "The original parsed code (and the copy button payload) stays intact")
                let actualSize = rendered.fittingSize
                let expectedSize = expected.fittingSize
                XCTAssertEqual(actualSize.height, expectedSize.height, accuracy: 1,
                               "Code block must render only its actual lines: \(source.debugDescription)")
                XCTAssertEqual(actualSize.width, expectedSize.width, accuracy: 1,
                               "Code indentation, internal blank lines and spaces must stay visible")
            }
        }

        let highlighted = MarkdownCodeText(source: "let value = 42\n", language: "swift", sourceRuns: [])
        let syntax = await MarkdownCodeText.highlight(highlighted.source, language: highlighted.language)
        XCTAssertEqual(String(try XCTUnwrap(syntax).characters), "let value = 42")
        XCTAssertEqual(MarkdownCodeText(source: code, language: nil, sourceRuns: []).source, code)
    }

    func testPreviewScrollAlignsActualTextKitLineEvenWhenAlreadyVisible() async throws {
        let source = (0..<90).map { "Line \($0) 中文 👩‍🚀" }.joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: false, isFocused: false
        ))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 400, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        let offset = (source as NSString).range(of: "Line 40").location
        let target = NSRange(location: offset, length: 1)
        editor.scrollRangeToVisible(target)
        let layout = try XCTUnwrap(editor.textLayoutManager)
        let manager = try XCTUnwrap(editor.textContentStorage)
        let range = try XCTUnwrap(NSTextRange(target, in: manager))
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        let line = try XCTUnwrap(fragment.textLineFragments.first)
        let y = fragment.layoutFragmentFrame.minY + line.typographicBounds.minY
            + editor.textContainerOrigin.y
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: y - 35))
        scroll.reflectScrolledClipView(clip)
        XCTAssertGreaterThan(clip.bounds.minY, 0)
        XCTAssertLessThan(clip.bounds.minY, y)
        let originalSelection = editor.selectedRange()

        XCTAssertTrue(file.editorCoordinator?.showMarkdownSource(atUTF16Offset: offset) == true)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 2,
                       "Preview-originated scrolling must align the actual source line at the viewport top")
        XCTAssertEqual(editor.selectedRange(), originalSelection,
                       "Scrolling must not move the insertion point or steal the editor selection")
    }

    func testReaderSynchronizesTwoLoadedImagesInsideOneRichParagraph() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Markdown-Images-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        for name in ["first.png", "second.png"] {
            try png.write(to: folder.appendingPathComponent(name))
        }

        let before = String(repeating: "Prefix text 🧪 with rich Unicode. ", count: 55)
        let between = String(repeating: "Intermediate words and paragraph text. ", count: 65)
        let after = String(repeating: "Remaining content after the images. ", count: 45)
        let source = before + "![First](first.png) " + between + "![Second](second.png) " + after
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.blocks.count, 1)
        let first = (source as NSString).range(of: "![First](first.png)").location
        let second = (source as NSString).range(of: "![Second](second.png)").location
        let file = folder.appendingPathComponent("Document.md")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let resource = PreviewResource(path: file.path, directory: folder.path,
                                        backend: LocalWorkspaceBackend.shared)
        let firstPicture = try await resource.picture(XCTUnwrap(URL(string: "first.png")))
        XCTAssertEqual(firstPicture.poster.width, 320)
        func view(synced: Int?) -> MarkdownPreview {
            MarkdownPreview(document: document, revision: "image-same", resource: resource,
                            restoredSourceOffset: first,
                            synchronizedSourceOffset: synced)
        }

        let window = try visibleRenderingWindow(width: 320, height: 200)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view(synced: nil))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? []
                + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).first {
            $0.contentView.bounds.width > 200 && $0.contentView.bounds.height > 100
        })
        let initial = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > 100
        }, object: nil)
        await fulfillment(of: [initial], timeout: 6)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100,
                             "First loaded image must restore to its real viewport, not paragraph top. "
                                 + readerGeometry(scroll, host: host, window: window))
        let originalY = scroll.contentView.bounds.minY

        host.rootView = view(synced: second)
        host.layoutSubtreeIfNeeded()
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > originalY + 150
        }, object: nil)
        await fulfillment(of: [moved], timeout: 6)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, originalY + 150,
                             "Second image in same paragraph needs its own source-mapped viewport")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testReaderRestoresAndSynchronizesActualCanvasFormulasWithinOneParagraph() async throws {
        let firstPart = String(repeating: "Rich 中文 text with emoji 🧪 before formula. ", count: 55)
        let middle = String(repeating: "Intermediate text with nested structures and words. ", count: 65)
        let ending = String(repeating: "Final paragraphs of the same AST block. ", count: 55)
        let source = firstPart + "$x_i+y$ " + middle + "$z^2$ " + ending
        let document = try await MarkdownDocument.parse(source)
        XCTAssertEqual(document.blocks.count, 1)
        let first = (source as NSString).range(of: "$x_i+y$").location
        let second = (source as NSString).range(of: "$z^2$").location
        let resource = PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Formula.md",
                                        directory: "/tmp/Bailey-Markdown-Layout",
                                        backend: LocalWorkspaceBackend.shared)
        func view(synced: Int?) -> MarkdownPreview {
            MarkdownPreview(document: document, revision: "same", resource: resource,
                            restoredSourceOffset: first,
                            synchronizedSourceOffset: synced)
        }

        let window = try visibleRenderingWindow(width: 320, height: 200)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view(synced: nil))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? []
                + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).first {
            $0.contentView.bounds.width > 200 && $0.contentView.bounds.height > 100
        })
        let firstPosition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > 100
        }, object: nil)
        await fulfillment(of: [firstPosition], timeout: 5)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100,
                             "Canvas formula must restore its actual position, not the paragraph top. "
                                 + readerGeometry(scroll, host: host, window: window))
        let firstY = scroll.contentView.bounds.minY

        host.rootView = view(synced: second)
        host.layoutSubtreeIfNeeded()
        let secondPosition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > firstY + 140
        }, object: nil)
        await fulfillment(of: [secondPosition], timeout: 5)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, firstY + 140,
                             "Source offset for another formula in the same AST block must shift the reader")
    }

    func testReaderRestoresAndTracksExactGlyphWithinOneLongParagraph() async throws {
        let source = (0..<150).map { "token-\($0) 中文 👩‍🚀" }.joined(separator: " ")
        let parsed = try await MarkdownDocument.parse(source)
        XCTAssertEqual(parsed.blocks.count, 1)
        let first = (source as NSString).range(of: "token-50").location
        let second = (source as NSString).range(of: "token-110").location
        let resource = PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Source.md",
                                        directory: "/tmp/Bailey-Markdown-Layout",
                                        backend: LocalWorkspaceBackend.shared)
        func view(sourceOffset: Int?) -> MarkdownPreview {
            MarkdownPreview(document: parsed, revision: "same", resource: resource,
                            restoredSourceOffset: first,
                            synchronizedSourceOffset: sourceOffset,
                            onLocateSource: { _ in })
        }

        let window = try visibleRenderingWindow(width: 320, height: 200)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view(sourceOffset: nil))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? []
                + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).first {
            $0.contentView.bounds.width > 200 && $0.contentView.bounds.height > 100
        })
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > 75
        }, object: nil)
        await fulfillment(of: [restored], timeout: 4)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 75,
                             "Restoration must reach the glyph inside the first paragraph. "
                                 + readerGeometry(scroll, host: host, window: window))
        let initialY = scroll.contentView.bounds.minY

        // Native relayout can reset the clip without a user scroll gesture.
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let recovered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > 75
        }, object: nil)
        await fulfillment(of: [recovered], timeout: 4)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 75,
                             "A native clip reset must not discard the pending source anchor")

        host.rootView = view(sourceOffset: second)
        host.layoutSubtreeIfNeeded()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.contentView.bounds.minY > initialY + 75
        }, object: nil)
        await fulfillment(of: [advanced], timeout: 4)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, initialY + 75,
                             "Source offsets changing inside the same block must move the reader viewport")
    }

    func testMarkdownEncodingLineEndingEditUndoAndReviewedSavePreserveMappedBytes() async throws {
        let samples: [(TextFileEncoding, String)] = [
            (.utf8, "中文🧪"), (.utf8BOM, "中文🧪"),
            (.utf16LEBOM, "中文🧪"), (.utf16BEBOM, "中文🧪"),
            (.utf16LE, "中文🧪"), (.utf16BE, "中文🧪"),
            (.gbk, "模型装配件"), (.gb18030, "字符𠮷😀"),
            (.shiftJIS, "日本語かな"), (.windows1252, "Café résumé"), (.latin1, "café"),
        ]
        XCTAssertEqual(Set(samples.map { $0.0 }), Set(TextFileEncoding.choices))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (encoding, word) in samples {
            for endings in [["\n"], ["\r"], ["\r\n"], ["\r\n", "\n", "\r"]] {
                let context = "\(encoding.name) / \(endings.map { Array($0.utf8) })"
                let lines = ["---", "title: hiddenneedle", "---", "", "# \(word) section", "",
                             "Read **\(word)** &amp; [visible](hiddenneedle.md).", "",
                             "See [^note].", "", "[^note]: \(word) footnote"]
                let source = lines.enumerated().map { index, line in
                    line + (index == lines.count - 1 ? "" : endings[index % endings.count])
                }.joined()
                let original = try XCTUnwrap(encoding.encoded(source), context)
                let edited = source.replacingOccurrences(of: "section", with: "updated section")
                let draftBytes = try XCTUnwrap(encoding.encoded(edited), context)
                let externalBytes = try XCTUnwrap(encoding.encoded(source + "\nexternal"), context)
                let path = root.appendingPathComponent(UUID().uuidString + ".md")
                try original.write(to: path)
                let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                defer { file.retireContent() }
                file.reopen(using: encoding)
                try await file.waitForText()
                file.autoSaveSuspendedForClose = true
                XCTAssertEqual(file.fileEncoding, encoding, context)
                XCTAssertFalse(file.showsFilePreview, context)
                let consumer = UUID()
                await file.retainMarkdown(consumer)?.value
                defer { file.releaseMarkdown(consumer) }

                func verify(_ expected: String, title: String) async throws {
                    XCTAssertTrue(TextFileEncoding.hasIdenticalCodeUnits(file.text, expected), context)
                    await file.refreshMarkdown(for: consumer)?.value
                    let document = try XCTUnwrap(file.currentMarkdownSnapshot?.document, context)
                    XCTAssertEqual(document.headingOutline.first?.title, title, context)
                    let found = await MarkdownSelectionText.find(word, in: document)
                    let matches = try XCTUnwrap(found, context)
                    XCTAssertEqual(matches.count, 3, context)
                    let raw = expected as NSString
                    var start = 0
                    for index in 0..<matches.count {
                        let range = raw.range(of: word, options: .literal,
                                              range: NSRange(location: start, length: raw.length - start))
                        XCTAssertNotEqual(range.location, NSNotFound, context)
                        guard range.location != NSNotFound else { break }
                        XCTAssertEqual(matches.location(at: index)?.sourceOffset, range.location, context)
                        let ranges = matches.sourceRanges(at: index)
                        var position = range.location
                        for mapped in ranges {
                            XCTAssertEqual(mapped.location, position, context)
                            position = NSMaxRange(mapped)
                        }
                        XCTAssertEqual(position, NSMaxRange(range), context)
                        start = NSMaxRange(range)
                    }
                    let metadata = await MarkdownSelectionText.find("hiddenneedle", in: document)
                    let field = raw.range(of: "hiddenneedle", options: .literal)
                    XCTAssertEqual(metadata?.count, 1, "Only the metadata value is visible: \(context)")
                    XCTAssertEqual(metadata?.location(at: 0)?.sourceOffset, field.location, context)
                    XCTAssertEqual(metadata?.sourceRanges(at: 0), [field], context)
                    let entity = await MarkdownSelectionText.find("&", in: document)
                    XCTAssertEqual(entity?.sourceRanges(at: 0), [raw.range(of: "&amp;")], context)
                }

                try await verify(source, title: word + " section")
                XCTAssertEqual(try Data(contentsOf: path), original, context)
                XCTAssertFalse(file.isDirty, context)
                let host = NSHostingView(rootView: FileViewerView(file: file))
                let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                window.orderBack(nil)
                host.layoutSubtreeIfNeeded()
                let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView, context)
                let undo = file.documentUndoManager
                XCTAssertTrue(editor.undoManager === undo, context)
                editor.insertText("updated section", replacementRange: (source as NSString).range(of: "section"))
                editor.breakUndoCoalescing()
                XCTAssertNil(file.currentMarkdownSnapshot, context)
                try await verify(edited, title: word + " updated section")
                undo.undo()
                try await verify(source, title: word + " section")
                XCTAssertFalse(file.isDirty, context)
                undo.redo()
                try await verify(edited, title: word + " updated section")
                XCTAssertTrue(file.isDirty, context)
                XCTAssertEqual(try Data(contentsOf: path), original, context)

                try externalBytes.write(to: path, options: .atomic)
                await file.save()
                XCTAssertTrue(file.canCompareSaveConflict, context)
                XCTAssertTrue(file.isDirty, context)
                XCTAssertEqual(try Data(contentsOf: path), externalBytes, context)
                let review = try await file.compareSaveConflict()
                XCTAssertEqual(review.diskVersion, WorkspaceFileVersion(data: externalBytes), context)
                XCTAssertEqual(review.draftVersion, WorkspaceFileVersion(data: draftBytes), context)
                try await file.resolveSaveConflict(review)
                XCTAssertEqual(try Data(contentsOf: path), draftBytes, context)
                XCTAssertFalse(file.isDirty, context)
                undo.undo()
                try await verify(source, title: word + " section")
                await file.save()
                XCTAssertEqual(try Data(contentsOf: path), original, context)
                XCTAssertFalse(file.isDirty, context)
                XCTAssertNil(file.saveError, context)
                print("MARKDOWN_ENCODING_MATRIX \(context) passed")
            }
        }
    }

    func testFileTabSharesMarkdownRequestsAndReleasesLastConsumer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        let original = "# Original 中文\n\n[link](guide.md)\n"
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertNil(file.markdownSnapshot)
        let storage = file.nativeTextStorage
        let undo = file.documentUndoManager
        let reader = UUID(), outline = UUID()
        let readerTask = try XCTUnwrap(file.retainMarkdown(reader))
        let outlineTask = try XCTUnwrap(file.retainMarkdown(outline))
        XCTAssertEqual(readerTask, outlineTask, "Concurrent consumers must join the actual same parse task")
        await readerTask.value
        weak var first = file.currentMarkdownSnapshot
        XCTAssertEqual(first?.document.headingOutline.first?.title, "Original 中文")
        XCTAssertNil(file.refreshMarkdown(for: reader), "Current snapshots must not start another parse")
        file.releaseMarkdown(reader)
        XCTAssertTrue(file.currentMarkdownSnapshot === first)

        storage.replaceCharacters(in: NSRange(location: 2, length: 8), with: "Changed")
        XCTAssertNil(file.currentMarkdownSnapshot, "An edit invalidates navigation synchronously")
        XCTAssertTrue(file.markdownSnapshot === first, "The same target may keep its last readable result")
        let obsolete = try XCTUnwrap(file.refreshMarkdown(for: outline))
        storage.replaceCharacters(in: NSRange(location: 2, length: 7), with: "Current")
        let current = try XCTUnwrap(file.refreshMarkdown(for: outline))
        XCTAssertNotEqual(obsolete, current)
        XCTAssertTrue(obsolete.isCancelled)
        await obsolete.value
        await current.value
        XCTAssertEqual(file.currentMarkdownSnapshot?.document.headingOutline.first?.title, "Current 中文")
        XCTAssertNil(first, "Replacing the snapshot must release the previous semantic result")
        weak var latest = file.currentMarkdownSnapshot
        file.releaseMarkdown(outline)
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertNil(latest)
        storage.replaceCharacters(in: NSRange(location: 2, length: 7), with: "Source only")
        XCTAssertNil(file.refreshMarkdown(for: reader), "An unmounted consumer cannot start a parse")
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertTrue(file.nativeTextStorage === storage)
        XCTAssertTrue(file.documentUndoManager === undo)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
        XCTAssertTrue(file.isDirty)

        let abandoned = try XCTUnwrap(file.retainMarkdown(reader))
        file.releaseMarkdown(reader)
        XCTAssertTrue(abandoned.isCancelled)
        let reopened = try XCTUnwrap(file.retainMarkdown(reader))
        XCTAssertNotEqual(abandoned, reopened)
        await abandoned.value
        await reopened.value
        XCTAssertEqual(file.currentMarkdownSnapshot?.document.headingOutline.first?.title, "Source only 中文")
        file.retireContent()
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertNil(file.retainMarkdown(reader))
    }

    func testMarkdownSnapshotRejectsReloadedAndRenamedFileIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("old.md")
        let renamed = root.appendingPathComponent("new.md")
        try Data("# Before\n".utf8).write(to: original)
        let file = FileTab(path: original.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let consumer = UUID()
        await file.retainMarkdown(consumer)?.value
        defer { file.releaseMarkdown(consumer) }
        weak var beforeRename = file.currentMarkdownSnapshot
        XCTAssertNotNil(beforeRename)
        let storage = file.nativeTextStorage
        file.pendingMarkdownFragment = .snapshot("before")
        file.pendingMarkdownSource = (file.textPreviewRequestID, 2, true)
        try FileManager.default.moveItem(at: original, to: renamed)
        file.updatePath(renamed.path)
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertNil(beforeRename)
        XCTAssertNil(file.pendingMarkdownFragment)
        XCTAssertNil(file.pendingMarkdownSource)
        XCTAssertTrue(file.nativeTextStorage === storage)
        await file.refreshMarkdown(for: consumer)?.value
        XCTAssertEqual(file.currentMarkdownSnapshot?.document.headingOutline.first?.title, "Before")

        let changed = Data("# After reload 中文\n".utf8)
        try changed.write(to: renamed)
        weak var beforeReload = file.currentMarkdownSnapshot
        file.pendingMarkdownFragment = .snapshot("before")
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertNil(beforeReload)
        XCTAssertNil(file.pendingMarkdownFragment)
        XCTAssertFalse(file.nativeTextStorage === storage)
        await file.refreshMarkdown(for: consumer)?.value
        XCTAssertEqual(file.currentMarkdownSnapshot?.document.headingOutline.first?.title, "After reload 中文")
        let plain = root.appendingPathComponent("new.txt")
        try FileManager.default.moveItem(at: renamed, to: plain)
        file.updatePath(plain.path)
        XCTAssertNil(file.markdownSnapshot)
        XCTAssertNil(file.refreshMarkdown(for: consumer))
        XCTAssertEqual(try Data(contentsOf: plain), changed)
        XCTAssertFalse(file.isDirty)
    }

    func testFirstSourceMountWaitsForResolvedMarkdownLocation() async throws {
        let original = "first\n🧪second\nlast\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 180)
        var checked = false
        let resolved = await file.resolveMarkdownLocation(.init(line: 2, column: 3), fragment: nil) {
            if !checked {
                checked = true
                XCTAssertTrue(file.isPreparingMarkdownLocation)
                _ = host.fittingSize
                host.layoutSubtreeIfNeeded()
                XCTAssertNil(file.editorView, "A loaded document must not expose a default caret during navigation")
            }
            return true
        }
        XCTAssertTrue(checked)
        XCTAssertTrue(resolved)
        XCTAssertFalse(file.isPreparingMarkdownLocation)
        XCTAssertEqual(file.pendingMarkdownSource?.offset, 8)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 400, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            file.editorView?.layoutSubtreeIfNeeded()
            if file.editorView != nil, file.pendingMarkdownSource == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 8, length: 0))
        XCTAssertNil(file.pendingMarkdownSource)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testPendingSourceLocationUsesTheActualMountedDocumentVersion() async throws {
        let original = (0..<120).map { "Line \($0) 中文 👩‍🚀" }.joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let offset = (original as NSString).range(of: "Line 80").location
        file.pendingMarkdownSource = (file.textPreviewRequestID, offset, true)
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: false, isFocused: false
        ))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 180)
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        XCTAssertNil(scroll.window)
        XCTAssertNotNil(file.pendingMarkdownSource, "Constructing the native editor does not consume a location")
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "New revision\n")
        XCTAssertNil(file.pendingMarkdownSource)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 400, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0),
                       "An edit between construction and the first real layout invalidates the old location")

        let currentOffset = (file.text as NSString).range(of: "Line 80").location
        file.pendingMarkdownSource = (file.textPreviewRequestID, currentOffset, true)
        let coordinator = try XCTUnwrap(file.editorCoordinator)
        XCTAssertTrue(coordinator.consumePendingMarkdownSource(),
                      "Explicit navigation must consume the current source location")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: currentOffset, length: 0))
        XCTAssertNil(file.pendingMarkdownSource)

        file.pendingMarkdownSource = (file.textPreviewRequestID, file.nativeTextStorage.length + 1, true)
        XCTAssertFalse(coordinator.consumePendingMarkdownSource())
        XCTAssertEqual(editor.selectedRange(), NSRange(location: currentOffset, length: 0),
                       "Out-of-bounds navigation must not clamp to unrelated source")
        XCTAssertNil(file.pendingMarkdownSource)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testMarkdownSourceReportsDifferentUTF16OffsetsInsideOneWrappedParagraph() async throws {
        let source = String(repeating: "Long 中文 👩‍🚀 wrapped source text ", count: 160)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let consumer = UUID()
        await file.retainMarkdown(consumer)?.value
        defer { file.releaseMarkdown(consumer) }
        XCTAssertNotNil(file.currentMarkdownSnapshot)
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: true, isFocused: false
        ))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 270, height: 175),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
        let layout = editor.nativeLayoutManager
        let start = editor.nativeContentManager.documentRange.location
        let initial = try XCTUnwrap(layout.textLayoutFragment(for: start))
        let lines = initial.textLineFragments
        XCTAssertGreaterThan(lines.count, 36, "The single paragraph must wrap into many visual lines")
        var previous = -1
        for lineIndex in [15, 35] {
            let expected = lines[lineIndex].characterRange.location
            editor.scrollRangeToVisible(NSRange(location: expected, length: 0))
            let location = try XCTUnwrap(editor.nativeContentManager.location(start, offsetBy: expected))
            let currentFragment = try XCTUnwrap(layout.textLayoutFragment(for: location))
            let relative = editor.nativeContentManager.offset(
                from: currentFragment.rangeInElement.location, to: location
            )
            let visualLines = currentFragment.textLineFragments
            let selected = try XCTUnwrap(visualLines.firstIndex {
                $0.characterRange.location <= relative && NSMaxRange($0.characterRange) > relative
            })
            let bottom = visualLines[selected].typographicBounds.maxY
            let previousBottom = selected == 0 ? visualLines[selected].typographicBounds.minY
                : visualLines[selected - 1].typographicBounds.maxY
            let y = currentFragment.layoutFragmentFrame.minY
                + (previousBottom + bottom) / 2 + editor.textContainerOrigin.y
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
            scroll.reflectScrolledClipView(clip)
            layout.textViewportLayoutController.layoutViewport()
            await Task.yield()
            XCTAssertEqual(clip.bounds.minY, y, accuracy: 2,
                           "The requested wrapped line must reach the viewport; document height: \(scroll.documentView?.frame.height ?? -1)")
            let visibleLineStart = visualLines[selected].characterRange.location
            XCTAssertEqual(file.markdownSourceOffset, visibleLineStart,
                           "Use the actual first visible glyph line after TextKit reflows the paragraph")
            XCTAssertGreaterThan(visibleLineStart, previous,
                                 "Scrolling within one AST paragraph must update its source coordinate")
            previous = visibleLineStart
        }
    }

    func testMarkdownSourceSynchronizationUsesTheActuallyVisibleNativeLine() async throws {
        let source = (0..<64).map { index in
            "# Section \(index)\n\n" + String(repeating: "长行 👩‍🚀 Markdown 字符 ", count: 12)
        }.joined(separator: "\n\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try await MarkdownDocument.parse(source)
        let expectedBlock = try XCTUnwrap(document.blocks.firstIndex { $0.anchor == "section-32" })
        let expectedSource = try XCTUnwrap(document.blocks[expectedBlock].sourceRange)
        for wraps in [false, true] {
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            let consumer = UUID()
            await file.retainMarkdown(consumer)?.value
            defer { file.releaseMarkdown(consumer) }
            XCTAssertNotNil(file.currentMarkdownSnapshot)
            let host = NSHostingView(rootView: SourceTextEditor(
                file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                palette: .theme(dark: false), wrapLines: wraps, isFocused: false
            ))
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 260, height: 170),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
            let editor = try XCTUnwrap(scroll.documentView as? NativeCodeTextView)
            if wraps {
                XCTAssertEqual(try XCTUnwrap(editor.textContainer?.size.width), scroll.contentView.bounds.width,
                               accuracy: 1, "The first layout must have the real width before source navigation")
            }
            let target = NSRange(location: expectedSource.location, length: 1)
            editor.scrollRangeToVisible(target)
            let layout = editor.nativeLayoutManager
            layout.textViewportLayoutController.layoutViewport()
            let range = try XCTUnwrap(NSTextRange(target, in: editor.nativeContentManager))
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
            let line = try XCTUnwrap(fragment.textLineFragments.first)
            let targetY = fragment.layoutFragmentFrame.minY + line.typographicBounds.midY
                + editor.textContainerOrigin.y
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: targetY))
            scroll.reflectScrolledClipView(clip)
            layout.textViewportLayoutController.layoutViewport()
            XCTAssertEqual(clip.bounds.minY, targetY, accuracy: 1)
            await Task.yield()
            XCTAssertEqual(file.markdownSourceOffset, expectedSource.location,
                           "Report the exact visible UTF-16 offset, not a prefetched block (wraps: \(wraps))")
        }
    }

    func testRenderedGlyphIndicesMeasureUTF16AcrossEmojiAndCombiningText() async {
        let literal = "A👩‍🚀e\u{301}Z"
        var measured: [Int] = []
        let view = Text(verbatim: literal)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                let indices = layouts.flatMap { entry in
                    entry.layout.flatMap { line in
                        line.flatMap { run in run.flatMap(\.characterIndices) }
                    }
                }
                let first = indices.min()
                let offsets = first.map { start in
                    Set(indices.map { start.distance(to: $0) }).sorted()
                } ?? []
                Color.clear.preference(key: MarkdownGlyphOffsets.self, value: offsets)
            }
            .onPreferenceChange(MarkdownGlyphOffsets.self) { measured = $0 }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 240, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await Task.yield()
        }
        XCTAssertEqual(measured.last, literal.dropLast().utf16.count)
        XCTAssertTrue(measured.contains("A👩‍🚀".utf16.count))
    }

    private struct MarkdownGlyphOffsets: PreferenceKey {
        static let defaultValue: [Int] = []

        static func reduce(value: inout [Int], nextValue: () -> [Int]) {
            value.append(contentsOf: nextValue())
        }
    }

    func testWrappedLinkPointerRegionsFollowNativeWindowResizing() async throws {
        func descendants(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let title = Array(repeating: "GitHub 中文 Unicode link", count: 36)
            .joined(separator: " ")
        let document = try await MarkdownDocument.parse("[\(title)](docs/guide.md)")
        let preview = MarkdownPreview(
            document: document, revision: "resize-link",
            resource: PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Resize.md",
                                       directory: "/tmp/Bailey-Markdown-Layout",
                                       backend: LocalWorkspaceBackend.shared)
        )
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 280, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: preview)
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        var lineCountByWidth: [Int] = []
        for width in [280, 640, 340] {
            window.setContentSize(NSSize(width: width, height: 500))
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                await Task.yield()
            }
            let overlay = try XCTUnwrap(descendants(in: host)
                .compactMap { $0 as? MarkdownCursorRectView }.first)
            let clip = try XCTUnwrap(descendants(in: host)
                .compactMap { $0 as? NSClipView }.first(where: {
                    guard let documentView = $0.documentView else { return false }
                    return overlay.isDescendant(of: documentView)
                }))
            let content = try XCTUnwrap(clip.documentView)
            let registered = content.trackingAreas.filter {
                ($0.owner as? MarkdownCursorRectView) === overlay
            }
            XCTAssertEqual(registered.count, overlay.linkRects.count,
                           "Every visible wrapped link line must have an exact cursor region")
            XCTAssertGreaterThan(overlay.linkRects.count, 1)
            for (source, area) in zip(overlay.linkRects, registered) {
                XCTAssertEqual(overlay.hoverDestination(at: CGPoint(x: source.midX, y: source.midY)), "docs/guide.md")
                let expected = overlay.convert(source, to: content)
                XCTAssertEqual(expected.minX, area.rect.minX, accuracy: 1)
                XCTAssertEqual(expected.minY, area.rect.minY, accuracy: 1)
            }
            lineCountByWidth.append(registered.count)
        }
        XCTAssertGreaterThan(lineCountByWidth[0], lineCountByWidth[1],
                             "Narrow Markdown must wrap links into more cursor regions")
        XCTAssertGreaterThan(lineCountByWidth[2], lineCountByWidth[1],
                             "Shrinking again must rebuild the true native link bounds")
    }

    func testLinkCursorRectsRemainAlignedAfterScrollingOneLargeParagraph() async throws {
        func descendants(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }

        let source = "[Start](guide.md) "
            + String(repeating: "word mixed Unicode 中文 café ", count: 450)
            + " [Finish](guide.md)"
        let document = try await MarkdownDocument.parse(source)
        let preview = MarkdownPreview(
            document: document, revision: "scroll-link",
            resource: PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Long.md",
                                       directory: "/tmp/Bailey-Markdown-Layout",
                                       backend: LocalWorkspaceBackend.shared)
        )
        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 440, height: 220),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: preview)
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await Task.yield()
        }
        let overlay = try XCTUnwrap(descendants(in: host)
            .compactMap { $0 as? MarkdownCursorRectView }.first)
        XCTAssertEqual(overlay.linkRects.count, 2)
        var ancestor: NSView? = overlay.superview
        while let view = ancestor, !(view is NSClipView) {
            ancestor = view.superview
        }
        let trackingSurface = try XCTUnwrap((ancestor as? NSClipView)?.documentView)

        func checkAlignment(_ stage: String) {
            let expected = overlay.linkRects
                .map { overlay.convert($0, to: trackingSurface) }
                .sorted { $0.minY < $1.minY }
            let actual = trackingSurface.trackingAreas
                .filter { ($0.owner as? MarkdownCursorRectView) === overlay }
                .map(\.rect)
                .sorted { $0.minY < $1.minY }
            XCTAssertEqual(actual.count, expected.count,
                           "Tracked link areas must follow both actual glyph runs at \(stage)")
            for (found, target) in zip(actual, expected) {
                XCTAssertEqual(found.minX, target.minX, accuracy: 1,
                               "Stale horizontal link cursor range at \(stage)")
                XCTAssertEqual(found.minY, target.minY, accuracy: 1,
                               "Stale vertical link cursor range at \(stage)")
                XCTAssertEqual(found.width, target.width, accuracy: 1)
                XCTAssertEqual(found.height, target.height, accuracy: 1)
            }
        }
        checkAlignment("first frame")
        let scroll = try XCTUnwrap(descendants(in: host)
            .compactMap { $0 as? NSScrollView }.first(where: {
                $0.contentView.bounds.height > 100 && $0.contentView.bounds.width > 150
            }))
        let content = try XCTUnwrap(scroll.documentView)
        let bottom = content.frame.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(bottom, 100)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await Task.yield()
        }
        checkAlignment("after scrolling without changing the Markdown text")
    }

    func testLongLinkedDocumentsKeepCursorTrackingBoundedWhileScrolling() async throws {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollViews)
        }

        let resource = PreviewResource(
            path: "/tmp/Bailey-Markdown-Layout/Links.md",
            directory: "/tmp/Bailey-Markdown-Layout",
            backend: LocalWorkspaceBackend.shared
        )
        for count in [500, 5_000, 20_000] {
            let source = (0..<count)
                .map { "Paragraph \($0) [document \($0)](docs/\($0).md) **highlighted**." }
                .joined(separator: "\n\n")
            let document = try await MarkdownDocument.parse(source)
            XCTAssertEqual(document.blocks.count, count)
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 420),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: MarkdownPreview(
                document: document, revision: "\(count)",
                resource: resource
            ))
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)

            let clock = ContinuousClock()
            let start = clock.now
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let first = start.duration(to: clock.now)
            func cursorTrackingCount(in view: NSView) -> Int {
                view.trackingAreas.filter { $0.owner is MarkdownCursorRectView }.count
                    + view.subviews.reduce(0) { $0 + cursorTrackingCount(in: $1) }
            }
            let tracking = { cursorTrackingCount(in: host) }
            XCTAssertGreaterThan(tracking(), 0,
                                 "A visible linked paragraph needs native hand-pointer tracking")
            XCTAssertLessThanOrEqual(tracking(), 256,
                                     "A long document must not register a tracking area for every link")
            guard let scroll = scrollViews(in: host).first(where: {
                $0.contentView.bounds.height > 200 && $0.contentView.bounds.width > 200
            }), let content = scroll.documentView else {
                window.close()
                return XCTFail("Expected scrollable Markdown content at \(count) paragraphs")
            }
            let bottom = max(0, content.frame.height - scroll.contentView.bounds.height)
            let scrollStart = clock.now
            scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let scrolling = scrollStart.duration(to: clock.now)
            XCTAssertLessThanOrEqual(tracking(), 256,
                                     "Old link hover areas must be replaced after scrolling")
            print("SWIFTMARKDOWN_LINKS paragraphs=\(count) first=\(first) "
                + "scroll=\(scrolling) tracking=\(tracking())")
            window.close()
        }
    }

    func testDefinitionAndFigureCaptionLinksMountInNativeReader() async throws {
        let source = """
            <dl><dt>Term</dt><dd><a href="guide.md">Definition link</a></dd></dl>

            <table>

            <tr><td><figure>

            <figcaption><a href="caption.md">Caption link</a></figcaption>

            </figure></td></tr>

            </table>
            """
        let document = try await MarkdownDocument.parse(source)
        let resource = PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Structures.md",
                                       directory: "/tmp/Bailey-Markdown-Layout",
                                       backend: LocalWorkspaceBackend.shared)
        let preview = MarkdownPreview(document: document, revision: "structures", resource: resource)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: preview)
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func linkRects(in view: NSView) -> [CGRect] {
            ((view as? MarkdownCursorRectView)?.linkRects ?? []) + view.subviews.flatMap(linkRects)
        }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if linkRects(in: host).count >= 2 { break }
            await Task.yield()
        }
        let links = linkRects(in: host)
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy { $0.width > 0 && $0.height > 0 })
    }

    func testHTMLTableLayoutPlacesMergedCellsAtRealTrackBoundaries() async throws {
        let projection = try XCTUnwrap(MarkdownHTML.parse("""
            <table><tr><th colspan="2">Group</th><th>Score</th></tr>
            <tr><th rowspan="2">Material</th><td>First</td><td>10</td></tr>
            <tr><td colspan="2">Second</td></tr></table>
            """))
        guard case .table(_, let rows)? = projection.nodes.first else { return XCTFail("Missing table") }
        var frames: [String: CGRect] = [:]
        let surface = MarkdownTableLayout(rows: rows) {
            ForEach(rows.indices, id: \.self) { row in
                ForEach(rows[row].cells.indices, id: \.self) { column in
                    Text(verbatim: MarkdownSelectionText.plainHTMLText(rows[row].cells[column].nodes))
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onGeometryChange(for: CGRect.self, of: {
                            $0.frame(in: .named("table"))
                        }, action: { frames["\(row):\(column)"] = $0 })
                }
            }
        }
        .coordinateSpace(name: "table")
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: surface)
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if frames.count == 6 { break }
            await Task.yield()
        }
        XCTAssertEqual(frames.count, 6)
        let group = try XCTUnwrap(frames["0:0"])
        let score = try XCTUnwrap(frames["0:1"])
        let material = try XCTUnwrap(frames["1:0"])
        let first = try XCTUnwrap(frames["1:1"])
        let number = try XCTUnwrap(frames["1:2"])
        let second = try XCTUnwrap(frames["2:0"])
        XCTAssertGreaterThan(first.width, 16)
        XCTAssertGreaterThan(first.height, 16)
        XCTAssertEqual(group.minX, material.minX, accuracy: 0.5)
        XCTAssertEqual(group.maxX, first.maxX, accuracy: 0.5)
        XCTAssertEqual(score.minX, number.minX, accuracy: 0.5)
        XCTAssertEqual(material.maxX, first.minX, accuracy: 0.5)
        XCTAssertEqual(material.maxX, second.minX, accuracy: 0.5)
        XCTAssertEqual(second.maxX, number.maxX, accuracy: 0.5)
        XCTAssertEqual(group.maxY, first.minY, accuracy: 0.5)
        XCTAssertEqual(first.maxY, second.minY, accuracy: 0.5)
        XCTAssertEqual(material.maxY, second.maxY, accuracy: 0.5)
    }

    func testDetailsContinuationMountsOnlyExpandedMarkdownLinks() async throws {
        let source = """
            <details><summary>Summary</summary>

            **Body** [linked text](guide.md)

            </details>
            """
        let closed = try await MarkdownDocument.parse(source)
        let opened = try await MarkdownDocument.parse(source.replacingOccurrences(of: "<details>", with: "<details open>"))
        let resource = PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Details.md",
                                       directory: "/tmp/Bailey-Markdown-Layout",
                                       backend: LocalWorkspaceBackend.shared)
        func view(_ document: MarkdownDocument, revision: String) -> AnyView {
            AnyView(MarkdownPreview(document: document, revision: revision, resource: resource))
        }
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view(closed, revision: "closed-details"))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func linkRects(in view: NSView) -> [CGRect] {
            ((view as? MarkdownCursorRectView)?.linkRects ?? []) + view.subviews.flatMap(linkRects)
        }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await Task.yield()
        }
        XCTAssertTrue(linkRects(in: host).isEmpty, "Collapsed Markdown must not mount its link")
        host.rootView = view(opened, revision: "opened-details")
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if !linkRects(in: host).isEmpty { break }
            await Task.yield()
        }
        XCTAssertFalse(linkRects(in: host).isEmpty, "Expanded Markdown must render its actual link glyphs")
    }

    func testLinkPointerRectanglesComeFromVisibleSwiftUITextRuns() async throws {
        let document = try await MarkdownDocument.parse(
            "Before [**linked text**](guide.md) and after.\n\nAnother paragraph."
        )
        let preview = MarkdownPreview(
            document: document, revision: "link-rect",
            resource: PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Pointer.md",
                                       directory: "/tmp/Bailey-Markdown-Layout",
                                       backend: LocalWorkspaceBackend.shared)
        )
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(preview))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        func cursorViews(in view: NSView) -> [MarkdownCursorRectView] {
            let own = (view as? MarkdownCursorRectView).map { [$0] } ?? []
            return own + view.subviews.flatMap(cursorViews)
        }
        var overlays: [MarkdownCursorRectView] = []
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            overlays = cursorViews(in: host)
            if overlays.contains(where: { !$0.linkRects.isEmpty }) { break }
            await Task.yield()
        }
        XCTAssertFalse(overlays.isEmpty, "SwiftUI must host an AppKit cursor-rect overlay")
        let glyphRects = overlays.flatMap(\.linkRects)
        XCTAssertFalse(glyphRects.isEmpty,
                       "Text.Layout must expose exact linked text run bounds")
        for overlay in overlays {
            XCTAssertGreaterThan(overlay.bounds.width, 0)
            XCTAssertGreaterThan(overlay.bounds.height, 0)
            for rect in overlay.linkRects {
                XCTAssertGreaterThan(rect.width, 0)
                XCTAssertGreaterThan(rect.height, 0)
                XCTAssertTrue(overlay.bounds.intersects(rect), "Link glyph must be inside active cursor-rect view")
            }
        }
        func activeLinkAreas(in view: NSView) -> [NSTrackingArea] {
            view.trackingAreas.filter { $0.owner is MarkdownCursorRectView }
                + view.subviews.flatMap(activeLinkAreas)
        }
        XCTAssertFalse(activeLinkAreas(in: host).isEmpty,
                       "Link hover must be tracked in its scrolling content coordinates")
        host.rootView = AnyView(Text("New document without Markdown links"))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertTrue(activeLinkAreas(in: host).isEmpty,
                      "Switching documents must release the old link tracking areas")
    }

    private func textBitmap(_ content: some View, dark: Bool) throws -> NSBitmapImageRep {
        let window = try visibleRenderingWindow(width: 320, height: 80)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    func testHTMLMarkPaintsNativeTextAndRetainsLinkAttributesAcrossAppearances() async throws {
        let savedLight = Theme.terminal(dark: false).name
        let savedDark = Theme.terminal(dark: true).name
        Theme.reloadSelection(light: Theme.defaultLightThemeName, dark: Theme.defaultDarkThemeName)
        defer { Theme.reloadSelection(light: savedLight, dark: savedDark) }
        let source = "Before <MARK>MMMMMMMM</mark> [<MARK>Guide</MARK>](guide.md) <Q>中文</Q>."
        let document = try await MarkdownDocument.parse(source)
        guard case .paragraph(let inline) = document.blocks.first?.content else {
            return XCTFail("Expected native formatted paragraph")
        }
        let attributed = MarkdownNativeText.attributed(inline)
        let marked = attributed.runs.filter { $0.backgroundColor != nil }
        XCTAssertEqual(marked.map { String(attributed[$0.range].characters) }, ["MMMMMMMM", "Guide"])
        XCTAssertEqual(marked.last?.link?.relativeString, "guide.md")
        let markedText: [MarkdownInline] = [.format(.highlighted, [.text("MMMMMMMM")])]
        let plainText: [MarkdownInline] = [.text("MMMMMMMM")]
        for dark in [false, true] {
            let theme = Theme.terminal(dark: dark)
            func view(_ nodes: [MarkdownInline]) -> some View {
                MarkdownNativeText.make(nodes)
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(Color(nsColor: theme.foregroundNSColor))
                    .frame(width: 320, height: 80)
                    .background(Color(nsColor: theme.backgroundNSColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
            }
            let plain = try textBitmap(view(plainText), dark: dark)
            let highlight = try textBitmap(view(markedText), dark: dark)
            XCTAssertEqual(plain.pixelsWide, highlight.pixelsWide)
            XCTAssertEqual(plain.pixelsHigh, highlight.pixelsHigh)
            var changedBackgroundPixels = 0
            let base = try XCTUnwrap(plain.colorAt(x: 8, y: 8)?.usingColorSpace(.sRGB))
            for y in stride(from: 0, to: plain.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: plain.pixelsWide, by: 2) {
                    guard let original = plain.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          let revised = highlight.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let originalDelta = abs(original.redComponent - base.redComponent)
                        + abs(original.greenComponent - base.greenComponent)
                        + abs(original.blueComponent - base.blueComponent)
                    let revisedDelta = abs(revised.redComponent - original.redComponent)
                        + abs(revised.greenComponent - original.greenComponent)
                        + abs(revised.blueComponent - original.blueComponent)
                    if originalDelta < 0.04, revisedDelta > 0.08 { changedBackgroundPixels += 1 }
                }
            }
            XCTAssertGreaterThan(changedBackgroundPixels, 100,
                                 "Marked native Text must visibly paint its background (dark=\(dark), base=\(base))")
            if changedBackgroundPixels <= 100 {
                for (name, bitmap) in [("plain", plain), ("marked", highlight)] {
                    let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
                    attachment.name = "\(name)-dark=\(dark)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    func testHTMLInsertAndDeleteDecorationsSurviveWrappingParagraphs() async throws {
        // Between the middle H glyphs, the native decorations paint different scanlines.
        // Calibrate against both real inline controls; blank captures cannot pass.
        let text = "HHHHHHHH"
        let resource = PreviewResource(path: "/README.md", directory: nil, backend: LocalWorkspaceBackend.shared)
        for dark in [false, true] {
            func inkRows(_ markup: String) async throws -> Set<Int> {
                let source = "<div>" + markup + "</div>"
                let document = try await MarkdownDocument.parse(source)
                guard case let .html(nodes)? = document.blocks.first?.content else {
                    XCTFail("Expected native HTML: \(source)")
                    return []
                }
                let range = (source as NSString).range(of: text)
                XCTAssertEqual(MarkdownSelectionText.copy(range, from: document), text)
                let view = MarkdownHTMLContent(nodes: nodes, resource: resource)
                    .font(.system(size: 24, design: .monospaced))
                    .foregroundStyle(dark ? Color.white : Color.black)
                    .fixedSize()
                    .frame(width: 320, height: 80)
                    .background(dark ? Color.black : Color.white)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let bitmap = try textBitmap(view, dark: dark)
                let background = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
                return Set(try (0..<bitmap.pixelsHigh).filter { y in
                    let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB))
                    return abs(pixel.redComponent - background.redComponent) > 0.25
                })
            }
            let plain = try await inkRows("<p>\(text)</p>")
            let underline = try await inkRows("<p><ins>\(text)</ins></p>").subtracting(plain)
            let strike = try await inkRows("<p><del>\(text)</del></p>").subtracting(plain)
            XCTAssertFalse(underline.isEmpty, "Inline underline must physically render")
            XCTAssertFalse(strike.isEmpty, "Inline strikethrough must physically render")
            XCTAssertTrue(underline.isDisjoint(with: strike))
            for (outer, inner, expected) in [("ins", "", underline), ("del", "", strike),
                                              ("ins", "del", underline.union(strike)),
                                              ("del", "ins", underline.union(strike))] {
                let paragraph = "<p>\(text)</p>"
                let nested = inner.isEmpty ? paragraph : "<\(inner)>\(paragraph)</\(inner)>"
                let actual = try await inkRows("<\(outer)>\(nested)</\(outer)>").subtracting(plain)
                XCTAssertEqual(actual, expected, "outer=\(outer), inner=\(inner), dark=\(dark)")
            }
        }
    }

    func testGitHubStylePreviewRendersAcrossLightDarkAndNarrowWidths() async throws {
        let markdown = """
            # Repository README

            > [!NOTE]
            > 本文包含 mixed Latin, 中文, and emoji 🧪.

            > [!TIP]
            > Read the examples first.

            > [!IMPORTANT]
            > Use the same source for preview and editing.

            > [!WARNING]
            > Long links and tables should not scroll the whole page sideways.

            > [!CAUTION]
            > Read-only tasks must not edit the document.

            A paragraph with **strong emphasis**, *italic*, ~~strike~~,
            `inline code`, and [**styled link**](docs/guide.md).

            ## Installation

            > Important: GitHub-flavored Markdown must remain readable with long quoted text
            > and links to [documentation](docs/guide.md).

            - [x] Completed task
            - [ ] Pending task
            - Nested list item **keeps bold**

            | File | Status | Comment |
            | :--- | :---: | ---: |
            | README.md | Ready | Excellent |
            | AGENTS.md | Review | Pending |

            ```swift
            let answer = 42
            print(answer)
            ```

            ### Additional notes

            The preview remains native, selectable, and keyboard accessible.
            """
        let document = try await MarkdownDocument.parse(markdown)
        let resource = PreviewResource(
            path: "/tmp/Bailey-Markdown-Primer/README.md",
            directory: "/tmp/Bailey-Markdown-Primer",
            backend: LocalWorkspaceBackend.shared
        )
        for (dimension, dark) in [(960.0, false), (960.0, true),
                                  (340.0, false), (340.0, true)] {
            let width = CGFloat(dimension)
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: width, height: 620),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let view = MarkdownPreview(document: document, revision: "README",
                                       resource: resource)
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let screenshot = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: screenshot, uniformTypeIdentifier: "public.png")
            attachment.name = "GitHub README \(Int(width))pt \(dark ? "dark" : "light")"
            attachment.lifetime = .keepAlways
            add(attachment)
            let expectedRails: [UInt32] = dark
                ? [0x4493F8, 0x3FB950, 0xAB7DF8, 0xD29922, 0xF85149]
                : [0x0969DA, 0x1A7F37, 0x8250DF, 0x9A6700, 0xD1242F]
            let input = try XCTUnwrap(bitmap.cgImage)
            let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(
                data: nil, width: input.width, height: input.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(input, in: CGRect(x: 0, y: 0, width: input.width, height: input.height))
            let normalized = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            let actualCanvas = try XCTUnwrap(normalized.colorAt(x: 5, y: normalized.pixelsHigh - 5))
            let themeCanvas = try XCTUnwrap(Theme.terminal(dark: dark).backgroundNSColor.usingColorSpace(.sRGB))
            XCTAssertEqual(actualCanvas.redComponent, themeCanvas.redComponent, accuracy: 0.025)
            XCTAssertEqual(actualCanvas.greenComponent, themeCanvas.greenComponent, accuracy: 0.025)
            XCTAssertEqual(actualCanvas.blueComponent, themeCanvas.blueComponent, accuracy: 0.025)
            let inset = width < 768 ? 17.0 : 47.0
            let railX = Int(inset * CGFloat(normalized.pixelsWide) / width)
            for color in expectedRails {
                let red = CGFloat((color >> 16) & 255) / 255
                let green = CGFloat((color >> 8) & 255) / 255
                let blue = CGFloat(color & 255) / 255
                let painted = (0..<normalized.pixelsHigh).count { row in
                    guard let actual = normalized.colorAt(x: railX, y: row) else {
                        return false
                    }
                    return abs(actual.redComponent - red) < 0.025
                        && abs(actual.greenComponent - green) < 0.025
                        && abs(actual.blueComponent - blue) < 0.025
                }
                XCTAssertGreaterThan(painted, 20, "Missing GitHub Alert \(String(color, radix: 16)) at \(width)pt dark=\(dark)")
            }
            XCTAssertEqual(host.bounds.width, width, accuracy: 1)
            window.close()
        }
    }

    func testRepositoryDocumentationRendersWithoutLosingContentInNarrowAndWideDocks() async throws {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollViews)
        }

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for relativePath in ["AGENTS.md", "docs/testing.md", "docs/features/editor.md"] {
            let url = repository.appendingPathComponent(relativePath)
            let original = try Data(contentsOf: url)
            let source = try XCTUnwrap(String(data: original, encoding: .utf8))
            let document = try await MarkdownDocument.parse(source)
            XCTAssertGreaterThan(document.blocks.count, 10, relativePath)
            XCTAssertTrue(document.blocks.contains {
                if case .heading = $0.content { return true }
                return false
            }, "Actual documentation must retain its headings: \(relativePath)")

            let resource = PreviewResource(
                path: url.path, directory: url.deletingLastPathComponent().path,
                backend: LocalWorkspaceBackend.shared
            )
            for (width, dark) in [(340.0, false), (960.0, true)] {
                let window = NSWindow(
                    contentRect: NSRect(x: -2000, y: -2000, width: width, height: 620),
                    styleMask: [.titled], backing: .buffered, defer: false
                )
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: MarkdownPreview(
                    document: document, revision: relativePath,
                    resource: resource
                ).environment(\.colorScheme, dark ? .dark : .light))
                host.sizingOptions = []
                window.contentView = host
                window.orderFront(nil)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()

                let scroll = try XCTUnwrap(scrollViews(in: host).first {
                    $0.contentView.bounds.width > 200 && $0.contentView.bounds.height > 200
                }, "Actual Markdown requires a scrollable content surface: \(relativePath)")
                let content = try XCTUnwrap(scroll.documentView)
                XCTAssertGreaterThan(content.frame.height, scroll.contentView.bounds.height,
                                     "Actual documentation should scroll: \(relativePath)")
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let snapshot = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                snapshot.name = "Real \(relativePath) \(Int(width))pt \(dark ? "dark" : "light")"
                snapshot.lifetime = .keepAlways
                add(snapshot)

                let bottom = content.frame.height - scroll.contentView.bounds.height
                scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0,
                                     "A long real Markdown file must reach its final blocks")
                window.close()
            }
            XCTAssertEqual(try Data(contentsOf: url), original,
                           "Rendering actual documentation must never change its bytes")
        }
    }

    func testMarkdownFindFillsFollowRenderedLinkAndInsertedTextInBothAppearances() async throws {
        let source = "# Find colors\n\nOpen [needle](guide.md) in the guide.\n\nKeep <ins>needle</ins> underlined."
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("Find-colors-\(UUID()).md")
        try Data(source.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let savedThemes = (Theme.terminal(dark: false).name, Theme.terminal(dark: true).name)
        Theme.reloadSelection(light: Theme.defaultLightThemeName, dark: Theme.defaultDarkThemeName)
        defer { Theme.reloadSelection(light: savedThemes.0, dark: savedThemes.1) }

        for dark in [false, true] {
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            XCTAssertTrue(file.setFilePreview(true))
            let window = try visibleRenderingWindow(width: 640, height: 300)
            window.isReleasedWhenClosed = false
            window.appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            let host = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false })
                .environment(\.colorScheme, dark ? .dark : .light))
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            defer { window.contentView = nil; window.close(); file.retireContent() }

            @MainActor func settle(_ condition: () -> Bool, line: UInt = #line) async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                repeat {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                XCTFail("Mounted Markdown Find did not settle", line: line)
                throw CancellationError()
            }
            @MainActor func capture(_ name: String) throws -> FindGlyphPixels {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let box = CGRect(x: 0, y: host.isFlipped ? 0 : host.bounds.height - 196, width: 252, height: 196)
                let bitmap = try FindGlyphPixels.bitmap(box, on: host)
                let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.png")
                attachment.name = "Find-fills-reader-\(dark ? "dark" : "light")-\(name)"
                attachment.lifetime = .keepAlways
                add(attachment)
                return try FindGlyphPixels(bitmap)
            }

            try await settle { file.currentMarkdownSnapshot != nil && file.markdownFind?.window === window }
            let find = try XCTUnwrap(file.markdownFind)
            try await Task.sleep(for: .milliseconds(100))
            let plain = try capture("clear")
            find.present()
            find.query = "needle"
            let request = MarkdownReaderFind.Request(revision: file.textPreviewRequestID, query: find.query,
                expanded: file.markdownDetailsState.expanded, collapsed: file.markdownCollapsedHeadings)
            try await settle { find.result(for: request)?.count == 2 }
            XCTAssertEqual(find.result(for: request)?.location(at: 0)?.sourceOffset, (source as NSString).range(of: "needle").location)
            try await Task.sleep(for: .milliseconds(100))
            let first = try capture("link-current")
            find.navigate(forward: true, request: request)
            try await settle { find.current == 1 }
            try await Task.sleep(for: .milliseconds(100))
            let second = try capture("underline-current")
            find.dismiss()
            try await Task.sleep(for: .milliseconds(100))
            let cleared = try capture("dismissed")
            XCTAssertEqual(plain.width, first.width)
            XCTAssertEqual(plain.height, first.height)
            XCTAssertEqual(first.width, second.width)
            XCTAssertEqual(first.height, second.height)
            XCTAssertEqual(plain.width, cleared.width)
            XCTAssertEqual(plain.height, cleared.height)
            var moreOrange = 0
            var lessOrange = 0
            var stillTinted = 0
            var linkPixels = CGRect.null
            var insertPixels = CGRect.null
            for y in 0..<plain.height {
                for x in 0..<plain.width {
                    let a = first.rgb(x: x, y: y)
                    let b = second.rgb(x: x, y: y)
                    let change = (a[0] - a[1]) - (b[0] - b[1])
                    if change > 18 {
                        lessOrange += 1
                        linkPixels = linkPixels.union(CGRect(x: x, y: y, width: 1, height: 1))
                    } else if change < -18 {
                        moreOrange += 1
                        insertPixels = insertPixels.union(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                    if zip(plain.rgb(x: x, y: y), cleared.rgb(x: x, y: y)).contains(where: { abs($0.0 - $0.1) > 8 }) {
                        stillTinted += 1
                    }
                }
            }
            XCTAssertGreaterThan(lessOrange, 100, "The rendered link must really change orange to yellow")
            XCTAssertGreaterThan(moreOrange, 100, "The inserted text must really change yellow to orange")
            XCTAssertLessThan(stillTinted, 8, "Closing Find must restore the real link and underlined markup pixels")
            let linkContrast = try [first.contrast(in: linkPixels), second.contrast(in: linkPixels)]
            let insertContrast = try [first.contrast(in: insertPixels), second.contrast(in: insertPixels)]
            for ratio in linkContrast + insertContrast { XCTAssertGreaterThan(ratio, 4.5) }
            print("FIND_READER_RENDER dark=\(dark) link=\(linkContrast), insert=\(insertContrast), "
                + "shifted=\(lessOrange)/\(moreOrange), remaining=\(stillTinted)")
            XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
        }
    }

    func testFindRevealsActualGlyphsInsideHorizontalReaderViewports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Markdown-Find-Horizontal-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let needle = "farneedle"
        let wide = String(repeating: "W", count: 180)
        let middleHeaders = Array(repeating: "Middle", count: 8).joined(separator: " | ")
        let middleValues = Array(repeating: "value", count: 8).joined(separator: " | ")
        let separators = Array(repeating: "---", count: 10).joined(separator: " | ")
        let htmlMiddle = String(repeating: "<td>value</td>", count: 8)
        let cases: [(String, String, String?)] = [
            ("gfm-table", "| Left | \(middleHeaders) | Right |\n| \(separators) |\n| \(wide) | \(middleValues) | \(needle) |", nil),
            ("html-table", "<table><tr><td>\(wide)</td>\(htmlMiddle)<td>\(needle)</td></tr></table>", nil),
            ("code", "~~~text\n\(wide) \(needle)\n~~~", nil),
            ("pre", "<pre>\(wide) \(needle)</pre>", nil),
            ("mermaid", "~~~mermaid\ninvalid \(wide) \(needle)\n~~~", "invalid \(wide) \(needle)\n"),
            ("nested-pre", "<table><tr><td>\(wide)</td><td><pre>\(wide) \(needle)</pre></td></tr></table>", nil)
        ]
        func scrollViews(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollViews(in:))
        }
        for (name, body, fallback) in cases {
            let source = "# Find\n\n\(needle)\n\n" + (0..<8).map { "Spacer paragraph \($0)" }.joined(separator: "\n\n") + "\n\n# Horizontal content\n\n" + body + "\n\nEnd"
            let path = root.appendingPathComponent(name + ".md")
            try Data(source.utf8).write(to: path)
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            XCTAssertTrue(file.setFilePreview(true))
            let window = try visibleRenderingWindow(width: 390, height: 510)
            window.isReleasedWhenClosed = false
            var reports: [MarkdownFindFallback] = []
            let host = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false }, resourceDirectory: root.path)
                .onPreferenceChange(MarkdownFindFallbackPreference.self) { reports = $0 })
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            defer { window.contentView = nil; window.close(); file.retireContent() }
            func settle(_ condition: () -> Bool) async throws -> Bool {
                let deadline = ContinuousClock.now + .seconds(4)
                repeat {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    if condition() { return true }
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                return false
            }
            let mounted = try await settle { file.currentMarkdownSnapshot != nil && file.markdownFind?.window === window }
            XCTAssertTrue(mounted, name)
            guard let find = file.markdownFind else { continue }
            let fallbackRange = (source as NSString).range(of: body)
            let fallbacks = fallback.map { [fallbackRange: $0] } ?? [:]
            func request() -> MarkdownReaderFind.Request {
                .init(revision: file.textPreviewRequestID, query: find.query,
                      expanded: file.markdownDetailsState.expanded, collapsed: file.markdownCollapsedHeadings,
                      fallbacks: fallbacks)
            }
            if let fallback {
                // A resource that has never mounted is not a known failure.
                file.pendingMarkdownFragment = .snapshot("horizontal-content")
                let resolved = try await settle {
                    reports.contains { $0.revision == file.textPreviewRequestID && $0.source == fallbackRange && $0.text == fallback }
                }
                XCTAssertTrue(resolved, "\(name) must first render a real failure")
                guard resolved else { continue }
            }
            find.present()
            find.query = needle
            let found = try await settle { find.result(for: request())?.count == 2 }
            XCTAssertTrue(found, "\(name) must have exactly two visible semantic matches")
            guard found else { continue }
            find.navigate(forward: true, request: request())
            func horizontal() -> [NSScrollView] {
                scrollViews(in: host).filter {
                    guard let document = $0.documentView else { return false }
                    return document.frame.width > $0.contentView.bounds.width + 100
                }
            }
            let revealed = try await settle {
                find.current == 1 && horizontal().contains { $0.contentView.bounds.minX > 100 }
            }
            XCTAssertFalse(horizontal().isEmpty, "\(name) must have a real overflowing native horizontal viewport")
            XCTAssertTrue(revealed, "\(name) must scroll the actual horizontal viewport to reveal the active far-right glyph")
            XCTAssertEqual(find.result(for: request())?.location(at: 1)?.sourceOffset,
                           fallback == nil ? (source as NSString).range(of: needle, options: .backwards).location : fallbackRange.location)
            XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
            XCTAssertFalse(file.isDirty)
            if revealed, let scroll = horizontal().first(where: { $0.contentView.bounds.minX > 100 }) {
                // Verify the reader canvas, not just the scrollbar position. Cache only the
                // actual native content viewport, avoiding the floating Find controls.
                let clip = scroll.contentView
                let horizontalOrigin = clip.bounds.minX
                func capture() throws -> (bitmap: NSBitmapImageRep, width: CGFloat) {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    // Horizontal reveal can finish before the outer lazy reader
                    // settles vertically. Sample the clip's current position.
                    let rect = host.convert(clip.bounds, from: clip).intersection(host.bounds).insetBy(dx: 2, dy: 2)
                    XCTAssertGreaterThan(rect.width, 20)
                    XCTAssertGreaterThan(rect.height, 10)
                    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
                    host.cacheDisplay(in: rect, to: image)
                    return (image, rect.width)
                }
                try await Task.sleep(for: .milliseconds(100))
                let (active, activeWidth) = try capture()
                // Move the same already-revealed native clip, without issuing a new Find request.
                clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY))
                scroll.reflectScrolledClipView(clip)
                XCTAssertEqual(clip.bounds.minX, 0, accuracy: 1, name)
                let size = host.bounds.size
                window.setContentSize(NSSize(width: size.width + 20, height: size.height))
                let resized = try await settle { host.bounds.width > size.width + 10 }
                XCTAssertTrue(resized, name)
                await Task.yield()
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                XCTAssertEqual(clip.bounds.minX, 0, accuracy: 1, name)
                XCTAssertEqual(find.current, 1, name)
                XCTAssertEqual(find.result(for: request())?.count, 2, name)
                window.setContentSize(size)
                let restored = try await settle { abs(host.bounds.width - size.width) < 1 }
                XCTAssertTrue(restored, name)
                clip.scroll(to: NSPoint(x: horizontalOrigin, y: clip.bounds.minY))
                scroll.reflectScrolledClipView(clip)
                find.query = ""
                try await Task.sleep(for: .milliseconds(100))
                let (cleared, _) = try capture()
                XCTAssertEqual(clip.bounds.minX, horizontalOrigin, accuracy: 1)
                XCTAssertEqual(active.pixelsWide, cleared.pixelsWide)
                XCTAssertEqual(active.pixelsHigh, cleared.pixelsHigh)
                var highlightedPixels = 0
                var highlightedColumns = Set<Int>()
                for y in 0..<min(active.pixelsHigh, cleared.pixelsHigh) {
                    for x in 0..<min(active.pixelsWide, cleared.pixelsWide) {
                        guard let a = active.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              let b = cleared.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if (a.redComponent - a.blueComponent) - (b.redComponent - b.blueComponent) > 0.12 {
                            highlightedPixels += 1
                            highlightedColumns.insert(x)
                        }
                    }
                }
                XCTAssertGreaterThan(highlightedPixels, 10, "An active Find hit must paint real pixels in the native horizontal clip")
                let highlightedWidth = CGFloat(highlightedColumns.count) * activeWidth / CGFloat(active.pixelsWide)
                XCTAssertGreaterThan(highlightedWidth, 30, "\(name) must reveal the word, not only its first glyph")

            }
        }
    }

    func testMarkdownTableLayoutWrapsLongCellsAtAvailableWidth() async throws {
        let values = ["Name", "说明", "Status", String(repeating: "unbroken", count: 24),
                      String(repeating: "中文🛰️e\u{301}", count: 20), "first\n\nlast"]
        var heights: [CGFloat] = []
        for width: CGFloat in [280, 640, 280] {
            var frames: [Int: CGRect] = [:]
            let surface = MarkdownHorizontalScroll { viewportWidth in
                MarkdownTableLayout(columns: 3, rows: 2, availableWidth: viewportWidth) {
                    ForEach(values.indices, id: \.self) { index in
                        Text(verbatim: values[index])
                            .padding(8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("table")) },
                                              action: { frames[index] = $0 })
                    }
                }
                .coordinateSpace(name: "table")
            }
            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: width, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: surface)
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                await Task.yield()
            }
            XCTAssertEqual(frames.count, values.count)
            let first = try XCTUnwrap(frames[3])
            let middle = try XCTUnwrap(frames[4])
            let last = try XCTUnwrap(frames[5])
            XCTAssertEqual(first.height, middle.height, accuracy: 0.5)
            XCTAssertEqual(first.height, last.height, accuracy: 0.5)
            XCTAssertGreaterThan(first.height, 50, "Long unbroken/CJK content must occupy real wrapped lines")
            XCTAssertLessThanOrEqual(last.maxX, width + 1, "Ordinary tables fit their actual viewport")
            XCTAssertEqual(first.maxX, middle.minX, accuracy: 0.5)
            XCTAssertEqual(middle.maxX, last.minX, accuracy: 0.5)
            heights.append(first.height)
            window.close()
        }
        XCTAssertGreaterThan(heights[0], heights[1])
        XCTAssertEqual(heights[0], heights[2], accuracy: 0.5)
    }

    func testRealMarkdownTableGlyphsWrapAtSmallDefaultAndLargeReaderFonts() async throws {
        let latin = String(repeating: "UNBROKEN", count: 20)
        let cjk = String(repeating: "中文🛰️e\u{301}", count: 24)
        let sources = [
            "| [Latin](left.md) | [CJK](right.md) |\n| --- | --- |\n| [\(latin)](left.md) | [\(cjk)](right.md) |",
            "<table><caption>Readable table caption</caption><tr><th><a href='left.md'>Latin</a></th><th><a href='right.md'>CJK</a></th></tr><tr><td><a href='left.md'>\(latin)</a></td><td><a href='right.md'>\(cjk)</a></td></tr></table>"
        ]
        let settings = AppSettings.shared
        let originalSize = settings.readerFontSize
        defer { settings.setFontSize(originalSize, for: .reader) }
        let resource = PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Table.md",
                                       directory: "/tmp/Bailey-Markdown-Layout", backend: LocalWorkspaceBackend.shared)
        for size in [8.0, 16, 32] {
            settings.setFontSize(size, for: .reader)
            for source in sources {
                let document = try await MarkdownDocument.parse(source)
                let window = try visibleRenderingWindow(width: 360, height: 620)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: MarkdownPreview(document: document, revision: source,
                                                                   resource: resource))
                host.sizingOptions = []
                window.contentView = host
                window.orderFront(nil)
                func glyphRects(_ view: NSView) -> [CGRect] {
                    let own = (view as? MarkdownCursorRectView)?.linkRects.map { host.convert($0, from: view) } ?? []
                    return own + view.subviews.flatMap(glyphRects)
                }
                for _ in 0..<20 {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    await Task.yield()
                }
                let rects = glyphRects(host)
                let top = try XCTUnwrap(rects.map(\.minY).min())
                let headers = rects.filter { abs($0.minY - top) < 1 }
                let starts = Set(headers.map { ($0.minX * 10).rounded() / 10 }).sorted()
                XCTAssertEqual(starts.count, 2, "Two actual header links, \(size)pt: \(rects)")
                if let right = starts.last, starts.count == 2 {
                    let body = rects.filter { $0.minY > top + CGFloat(size) * 0.6 }
                    let leftLines = Set(body.filter { $0.minX < right - 1 }.map { ($0.minY * 2).rounded() / 2 })
                    let rightLines = Set(body.filter { $0.minX >= right - 1 }.map { ($0.minY * 2).rounded() / 2 })
                    XCTAssertGreaterThan(leftLines.count, 1, "Actual Latin glyphs must wrap at \(size)pt")
                    XCTAssertGreaterThan(rightLines.count, 1, "Actual CJK/emoji glyphs must wrap at \(size)pt")
                    XCTAssertTrue(body.allSatisfy { $0.minX >= -1 && $0.maxX <= host.bounds.width + 1 },
                                  "A normal two-column table must not crop or escape the reader: \(body)")
                }
                window.close()
            }
        }
    }

    func testLongMarkdownCellDoesNotSqueezeOtherColumnsWhenResizing() async throws {
        let longValue = String(repeating: "Unbroken", count: 72)
        let sources = [
            """
            | [Details](details.md) | [Version number](version.md) | [Build target](build.md) |
            | :--- | :---: | ---: |
            | \(longValue) | `v1.0` | macOS |
            """,
            """
            <table><tr><th><a href="details.md">Details</a></th>
            <th align="center"><a href="version.md">Version number</a></th>
            <th align="right"><a href="build.md">Build target</a></th></tr>
            <tr><td>\(longValue)</td><td><code>v1.0</code></td><td>macOS</td></tr></table>
            """
        ]
        let settings = AppSettings.shared
        let originalSize = settings.readerFontSize
        defer { settings.setFontSize(originalSize, for: .reader) }
        settings.setFontSize(17, for: .reader)
        let resource = PreviewResource(path: "/tmp/Bailey-Markdown-Layout/Skewed.md",
                                       directory: "/tmp/Bailey-Markdown-Layout", backend: LocalWorkspaceBackend.shared)
        for source in sources {
            func glyphRects(_ view: NSView, in host: NSView) -> [CGRect] {
                let own = (view as? MarkdownCursorRectView)?.linkRects.map { host.convert($0, from: view) } ?? []
                return own + view.subviews.flatMap { glyphRects($0, in: host) }
            }

            let document = try await MarkdownDocument.parse(source)
            let window = try visibleRenderingWindow(width: 520, height: 620)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: MarkdownPreview(document: document, revision: source,
                                                               resource: resource))
            host.sizingOptions = []
            window.contentView = host
            window.orderBack(nil)

            for width: CGFloat in [520, 300, 520] {
                window.setContentSize(CGSize(width: width, height: 620))
                for _ in 0..<20 {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    await Task.yield()
                }
                let rects = glyphRects(host, in: host)
                XCTAssertFalse(rects.isEmpty, "Expected actual header link glyphs")
                XCTAssertTrue(rects.allSatisfy { $0.minX >= -1 && $0.maxX <= width + 1 },
                              "The visible table must stay inside the reader at \(width)pt")
                if width == 520 {
                    let baselines = Set(rects.map { ($0.midY * 2).rounded() / 2 })
                    XCTAssertEqual(baselines.count, 1,
                                   "Short headers should fit on one line even alongside a very long cell: \(rects)")
                    let starts = Set(rects.map { ($0.minX * 2).rounded() / 2 })
                    XCTAssertEqual(starts.count, 3, "All three column links should remain visible")
                }
            }
        }
    }

    func testWideGFMTableScrollsHorizontallyWithoutExpandingTheDocument() async throws {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollViews)
        }
        let source = [
            "# Wide GFM table", "",
            "| " + (0..<14).map { "Column \($0)" }.joined(separator: " | ") + " |",
            "| " + Array(repeating: "---", count: 14).joined(separator: " | ") + " |",
            "| " + Array(repeating: "Markdown content", count: 14).joined(separator: " | ") + " |"
        ].joined(separator: "\n")
        let document = try await MarkdownDocument.parse(source)
        let resource = PreviewResource(
            path: "/tmp/Bailey-Markdown-Layout/Wide.md",
            directory: "/tmp/Bailey-Markdown-Layout",
            backend: LocalWorkspaceBackend.shared
        )
        for width in [340.0, 520.0] {
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: width, height: 620),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: MarkdownPreview(
                document: document, revision: source,
                resource: resource
            ))
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let candidates = scrollViews(in: host)
            guard let horizontal = candidates.first(where: {
                guard let documentView = $0.documentView else { return false }
                return $0.contentView.bounds.width < width - 10
                    && documentView.frame.width > $0.contentView.bounds.width + 100
            }) else {
                window.close()
                return XCTFail("Wide GFM table must have its own scrollable width at \(Int(width))pt")
            }
            guard let documentView = horizontal.documentView else {
                window.close()
                return XCTFail("Missing GFM table scroll content")
            }
            let right = documentView.frame.width - horizontal.contentView.bounds.width
            horizontal.contentView.scroll(to: NSPoint(x: right, y: 0))
            horizontal.reflectScrolledClipView(horizontal.contentView)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertGreaterThan(horizontal.contentView.bounds.minX, 100,
                                 "The last table column must remain reachable at \(Int(width))pt")
            XCTAssertEqual(host.bounds.width, width, accuracy: 1)
            window.close()
        }
    }

    func testNativePreviewFirstFrameAndLongDocumentScrolling() async throws {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollViews)
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Markdown-Mixed-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="80" height="32"><rect width="80" height="32" fill="#0969da"/></svg>
            """
        try Data(svg.utf8).write(to: folder.appendingPathComponent("asset.svg"))
        let resource = PreviewResource(path: folder.appendingPathComponent("README.md").path,
                                        directory: folder.path, backend: LocalWorkspaceBackend.shared)
        for count in [500, 5_000, 20_000] {
            var lines: [String] = []
            func section(_ index: Int) -> [String] {
                [
                    "## Section \(index) 中文 🧪", "",
                    "Paragraph e\u{301} [anchor](#section-0-中文-) with $x_i+y$ and **emphasis**.", "",
                    "> [!NOTE]", "> A mixed-content reading fixture.", "",
                    "- [x] Checked", "  - Nested step", "",
                    "| 名称 | Value |", "| --- | ---: |", "| العربية | \(index) |", "",
                    "```swift", "let sample = \(index)", "```", "",
                    "<details>", "<summary>Method</summary>", "<p>HTML &amp; text</p>", "</details>", "",
                    index.isMultiple(of: 4) ? "![Scoped SVG](asset.svg)" : "![Missing resource](missing.png)", ""
                ]
            }
            let sectionHeight = section(0).count
            for index in 0..<((count - 1) / sectionHeight) {
                lines += section(index)
            }
            while lines.count < count - 1 { lines.append("") }
            lines.append("## End marker")
            let text = lines.joined(separator: "\n")
            let clock = ContinuousClock()
            let parseStart = clock.now
            let document = try await MarkdownDocument.parse(text)
            let parse = parseStart.duration(to: clock.now)
            XCTAssertEqual(document.headingOutline.last?.title, "End marker")
            XCTAssertEqual(document.headingOutline.count, (count - 1) / sectionHeight + 1)
            let preview = MarkdownPreview(document: document, revision: "0",
                                          resource: resource)
                .environment(\.colorScheme, .dark)
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: 340, height: 600),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: preview)
            host.sizingOptions = []
            let start = clock.now
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let first = start.duration(to: clock.now)
            guard let scroll = scrollViews(in: host).first(where: {
                $0.contentView.bounds.height > 200 && $0.contentView.bounds.width > 200
            }), let content = scroll.documentView else {
                window.close()
                return XCTFail("Expected a native scroll container at \(count) paragraphs")
            }
            XCTAssertGreaterThan(content.frame.height, scroll.contentView.bounds.height,
                                 "Lazy preview must be scrollable at \(count) mixed lines")
            var warm: [Duration] = []
            for sample in 1...30 {
                let warmStart = clock.now
                scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(sample * 124)))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                warm.append(warmStart.duration(to: clock.now))
            }
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 1000)
            let scrollStart = clock.now
            let endHeading = try XCTUnwrap(document.headingOutline.last)
            host.rootView = MarkdownPreview(document: document, revision: "0",
                                            resource: resource,
                                            synchronizedSourceOffset: endHeading.identity.offset)
                .environment(\.colorScheme, .dark)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let atEnd = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                scroll.contentView.bounds.minY > content.frame.height - 2 * scroll.contentView.bounds.height
            }, object: nil)
            await fulfillment(of: [atEnd], timeout: 5)
            let scrolling = scrollStart.duration(to: clock.now)
            XCTAssertGreaterThan(scroll.contentView.bounds.maxY,
                                 content.frame.height - scroll.contentView.bounds.height,
                                 "Jump into the final viewport even if the lazy height estimate is revised")
            warm.sort()
            var usage = rusage()
            _ = getrusage(RUSAGE_SELF, &usage)
            print("SWIFTMARKDOWN_LAYOUT mixed_lines=\(count) width=340 dark=true parse=\(parse) first=\(first) "
                    + "jump_end=\(scrolling) warm_p50=\((warm[14] + warm[15]) / 2) warm_p95=\(warm[28]) worst=\(warm[29]) "
                    + "process_peak_rss_mib=\(Double(usage.ru_maxrss) / 1_048_576)")
            window.close()
        }
    }
}

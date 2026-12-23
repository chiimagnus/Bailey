import AppKit
import CoreText
import PDFKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor final class PDFDocumentPreviewTests: XCTestCase {
    private lazy var pane = PDFPaneHost()
    private lazy var paneSurface = DocumentSurface()
    private let paneIdentity = UUID()

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/" + name)
    }

    private func load(_ url: URL, workspace: String? = nil) async -> FileTab {
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: workspace)
        file.loadIfNeeded()
        try? await file.waitForText()
        return file
    }

    private func wait(seconds: Int = 12, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makePreview(_ file: FileTab) async throws -> PDFDocumentPreview {
        file.prepareDocumentPreview()
        let owner = try XCTUnwrap(file.pdfPreview)
        try await mount(owner, in: pane, surface: paneSurface, identity: paneIdentity)
        return owner
    }

    private func mount(_ owner: PDFDocumentPreview, in host: PDFPaneHost, surface: DocumentSurface,
                       identity: UUID) async throws {
        host.mount(owner, in: surface, identity: identity) { _ in }
        try await wait { owner.view?.document != nil || owner.error != nil }
        XCTAssertNil(owner.error)
    }

    func testHoverDestinationUsesActualPDFLinkAnnotationsAndNavigationPolicy() throws {
        let document = try XCTUnwrap(PDFDocument(url: fixture("PDF/link-controls.pdf")))
        let first = try XCTUnwrap(document.page(at: 0))
        let view = ReadOnlyPDFView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.document = document
        view.displayMode = .singlePageContinuous
        view.autoScales = true
        view.layoutSubtreeIfNeeded()
        let links = first.annotations.filter { $0.type == "Link" }
        XCTAssertEqual(links.count, 2)
        for annotation in links {
            let center = CGPoint(x: annotation.bounds.midX, y: annotation.bounds.midY)
            let point = view.convert(center, from: first)
            let expected: String
            if let action = annotation.action as? PDFActionURL {
                expected = try XCTUnwrap(action.url).absoluteString
                XCTAssertEqual(view.hoverDestination(at: point), expected)
                view.allowsExternalLinks = false
                XCTAssertNil(view.hoverDestination(at: point))
                view.allowsExternalLinks = true
            } else {
                expected = String(localized: "Page \(2)", table: "Editor")
                XCTAssertEqual(view.hoverDestination(at: point), expected)
                view.allowsExternalLinks = false
                XCTAssertEqual(view.hoverDestination(at: point), expected)
                view.allowsExternalLinks = true
            }
        }
        XCTAssertNil(view.hoverDestination(at: CGPoint(x: -100, y: -100)))
        XCTAssertEqual(view.currentPage, first, "Hover must not follow a page destination")
    }

    func testRealPDFUsesItsOwnReadOnlyDocumentContent() async throws {
        let url = fixture("document.pdf")
        let original = try Data(contentsOf: url)
        let file = await load(url)
        defer { file.retireContent() }
        guard case .document(let document) = file.content else { return XCTFail("PDF must not become text, raster or an unavailable file") }
        XCTAssertEqual(document.kind, .pdf)
        XCTAssertFalse(file.canPreviewFile)
        XCTAssertFalse(file.offersTextEncoding)
        XCTAssertNil(file.pdfPreview, "A metadata consumer does not prepare a native PDF view")
        XCTAssertNil(file.documentPreview)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testLargeLocalPDFStillShowsItsLastPageAfterTheOriginalIsTruncated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("大图文.pdf")
        let pageCount = 28
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &page, nil))
        let width = 1536, height = 1024
        for index in 1...pageCount {
            var pixels = Data(count: width * height * 3)
            pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                arc4random_buf(bytes.baseAddress, bytes.count)
            }
            let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
            let image = try XCTUnwrap(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
                bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [],
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            ))
            context.beginPDFPage(nil)
            context.draw(image, in: CGRect(x: 20, y: 150, width: 572, height: 450))
            context.textPosition = CGPoint(x: 24, y: 72)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
                string: "BAILEY-LARGE-PDF-\(index)-END", attributes: [.font: NSFont.systemFont(ofSize: 24)]
            )), context)
            context.endPDFPage()
        }
        context.closePDF()
        let length = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(length, ReadOnlyDocument.pdfInputLimit - (4 << 20))
        XCTAssertLessThanOrEqual(length, ReadOnlyDocument.pdfInputLimit)

        let file = await load(url)
        defer { file.retireContent() }
        guard case .document(let accepted) = file.content else {
            return XCTFail("Large PDF must not inherit the text editor's byte limit")
        }
        XCTAssertEqual(accepted.data.count, length)
        await file.save()
        XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, length)

        // The accepted version must not map the mutable original file directly.
        let writer = try FileHandle(forWritingTo: url)
        try writer.truncate(atOffset: 0)
        try writer.close()
        let preview = try await makePreview(file)
        XCTAssertEqual(preview.pageCount, pageCount)
        let last = preview.view?.document?.page(at: pageCount - 1)
        XCTAssertTrue(last?.string?.contains("BAILEY-LARGE-PDF-\(pageCount)-END") == true)

        file.refreshWhenSelected()
        try? await file.waitForText()
        XCTAssertNil(file.pdfPreview, "Reloading must retire the previously accepted PDF")
    }

    func testLargePDFPreservesTheOwnLimitAndHostBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("over.pdf")
        try Data("%PDF-1.7\n".utf8).write(to: path)
        let writer = try FileHandle(forWritingTo: path)
        try writer.truncate(atOffset: UInt64(ReadOnlyDocument.pdfInputLimit + 1))
        try writer.close()
        do {
            _ = try await LocalWorkspaceBackend.shared.readMappedSnapshot(
                path: path.path, confinedTo: root.path, maxBytes: ReadOnlyDocument.pdfInputLimit,
                prefixCount: ReadOnlyDocument.pdfHeaderLength, acceptsPrefix: ReadOnlyDocument.hasPDFHeader
            )
            XCTFail("The large document budget still applies before allocating the private copy")
        } catch WorkspaceError.tooLarge { }
        let over = await load(path)
        defer { over.retireContent() }
        guard case .unavailable = over.content else { return XCTFail("The oversized file must not render") }
        XCTAssertTrue(over.canOpenDocumentExternally)
        let remote = await load(path, workspace: "ssh:pdf-budget")
        defer { remote.retireContent() }
        guard case .unavailable = remote.content else { return XCTFail("Do not read the local namesake") }
        XCTAssertFalse(remote.canOpenDocumentExternally)
    }

    func testNativePagesAndReadOnlyFormPersistAcrossMounts() async throws {
        let url = fixture("document.pdf")
        let original = try Data(contentsOf: url)
        let file = await load(url)
        defer { file.retireContent() }
        let preview = try await makePreview(file)
        let view = try XCTUnwrap(preview.view)
        let document = try XCTUnwrap(view.document)
        let last = try XCTUnwrap(document.page(at: 2))
        let widget = try XCTUnwrap(document.page(at: 0)?.annotations.first { $0.type == "Widget" })
        XCTAssertEqual(widget.widgetStringValue, "FORM-ORIGINAL")
        XCTAssertTrue(widget.isReadOnly)
        XCTAssertTrue(last.string?.contains("PAGE-3-END") == true)
        XCTAssertEqual(preview.pageCount, 3)
        let bounds = CGRect(x: 0, y: 0, width: 740, height: 560)
        let firstHost = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let secondHost = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        firstHost.isReleasedWhenClosed = false
        secondHost.isReleasedWhenClosed = false
        defer { firstHost.close(); secondHost.close() }
        firstHost.contentView = paneSurface
        firstHost.orderBack(nil)
        firstHost.contentView?.layoutSubtreeIfNeeded()
        preview.zoom(.reset)
        let initialFit = view.scaleFactor
        firstHost.setContentSize(CGSize(width: 860, height: bounds.height))
        firstHost.contentView?.layoutSubtreeIfNeeded()
        try await wait { view.scaleFactor > initialFit }
        view.go(to: last)
        XCTAssertTrue(view.currentPage === last)
        preview.zoom(.increase)
        let factor = view.scaleFactor
        let second = UUID()
        let secondSurface = DocumentSurface()
        secondHost.contentView = secondSurface
        secondHost.orderBack(nil)
        try await mount(preview, in: pane, surface: secondSurface, identity: second)
        preview.presentFind()
        pane.unmount(paneIdentity)
        XCTAssertTrue(preview.showsFind)
        XCTAssertTrue(preview.view === view)
        XCTAssertEqual(view.scaleFactor, factor, accuracy: 0.001)
        XCTAssertTrue(view.currentPage === last)
        preview.query = "中文正文"
        try await wait { preview.matches.count == 3 && !preview.isSearching }
        pane.unmount(second)
        XCTAssertFalse(preview.showsFind)
        XCTAssertNil(preview.view)
        XCTAssertNil(view.document)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testSwitchingDocumentsInOnePaneReusesNativeViewAndHandsOffState() async throws {
        let firstFile = await load(fixture("document.pdf"))
        let secondFile = await load(fixture("PDF/race.pdf"))
        defer { firstFile.retireContent(); secondFile.retireContent() }
        let first = try await makePreview(firstFile)
        secondFile.prepareDocumentPreview()
        let second = try XCTUnwrap(secondFile.pdfPreview)
        let bounds = CGRect(x: 0, y: 0, width: 720, height: 500)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        window.contentView = paneSurface
        window.orderBack(nil)
        let firstView = try XCTUnwrap(first.view)
        firstView.layoutSubtreeIfNeeded()
        let firstDocument = try XCTUnwrap(firstView.document)
        firstView.go(to: try XCTUnwrap(firstDocument.page(at: 2)))
        first.zoom(.increase)
        let zoom = firstView.scaleFactor
        first.presentFind()
        first.query = "SEARCH-NEEDLE"
        try await wait { first.matches.count == 3 }
        let secondMount = UUID()
        let secondSurface = DocumentSurface()
        window.contentView = secondSurface
        try await mount(second, in: pane, surface: secondSurface, identity: secondMount)
        pane.unmount(paneIdentity)
        firstView.layoutSubtreeIfNeeded()
        XCTAssertTrue(second.view === firstView, "Two documents in one live pane must not allocate two PDFViews")
        XCTAssertNil(first.view)
        XCTAssertEqual(firstView.document?.pageCount, 180)
        XCTAssertTrue(firstView.currentPage?.document === firstView.document)
        XCTAssertEqual(firstView.highlightedSelections?.count ?? 0, 0)
        XCTAssertFalse(first.showsFind)
        XCTAssertFalse(firstDocument.isFinding)
        pane.unmount(secondMount)
        XCTAssertNil(firstView.document)

        window.contentView = paneSurface
        try await mount(first, in: pane, surface: paneSurface, identity: UUID())
        firstView.layoutSubtreeIfNeeded()
        XCTAssertTrue(firstView.document === firstDocument, "A living same-version tab keeps its decoded document")
        XCTAssertEqual(first.page, 3)
        XCTAssertEqual(firstView.scaleFactor, zoom, accuracy: 0.001)
    }

    func testTwoPDFsInOneDockStackHaveIndependentNativeViewports() async throws {
        let first = await load(fixture("document.pdf"))
        let second = await load(fixture("PDF/race.pdf"))
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: fixture("document.pdf").deletingLastPathComponent().path,
                              layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let a = PaneTab(content: .file(first))
        let b = PaneTab(content: .file(second))
        project.append(a)
        project.append(b)
        XCTAssertTrue(project.dock.compose(.tab(b.id), with: .tab(a.id)))
        let stack = try XCTUnwrap(project.dock.composition(containing: .tab(a.id)))

        let window = NSWindow(contentRect: .init(x: -2200, y: -2200, width: 1150, height: 840),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        window.contentView = NSHostingView(rootView: ContentView(manager: manager))
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await wait {
            window.contentView?.layoutSubtreeIfNeeded()
            return first.pdfPreview?.view?.document?.pageCount == 3
                && second.pdfPreview?.view?.document?.pageCount == 180
        }
        let firstPDF = try XCTUnwrap(first.pdfPreview)
        let secondPDF = try XCTUnwrap(second.pdfPreview)
        let firstView = try XCTUnwrap(firstPDF.view)
        let secondView = try XCTUnwrap(secondPDF.view)
        XCTAssertTrue(firstView.window === window && secondView.window === window)
        XCTAssertFalse(firstView === secondView)
        secondPDF.stepPage(true)
        secondPDF.zoom(.increase)
        let state = (secondPDF.page, secondView.scaleFactor)

        XCTAssertTrue(manager.setDockMemberCollapsed(.tab(b.id), in: stack.id, collapsed: true, project: project))
        try await wait { secondPDF.view == nil }
        XCTAssertTrue(firstPDF.view === firstView)
        XCTAssertTrue(manager.setDockMemberCollapsed(.tab(b.id), in: stack.id, collapsed: false, project: project))
        try await wait { secondPDF.view?.window === window }
        XCTAssertEqual(secondPDF.page, state.0)
        XCTAssertEqual(try XCTUnwrap(secondPDF.view).scaleFactor, state.1, accuracy: 0.001)
        XCTAssertTrue(firstPDF.view === firstView)
    }

    func testIndependentSplitPanesAndAnotherWindowPreserveTheirOwnPDFState() async throws {
        let original = await load(fixture("document.pdf"))
        let moved = await load(fixture("PDF/race.pdf"))
        defer { original.retireContent(); moved.retireContent() }
        original.prepareDocumentPreview()
        moved.prepareDocumentPreview()
        let left = try XCTUnwrap(original.pdfPreview)
        let right = try XCTUnwrap(moved.pdfPreview)
        let leftHost = PDFPaneHost()
        let rightHost = PDFPaneHost()
        let otherHost = PDFPaneHost()
        let leftID = UUID()
        let rightID = UUID()
        let otherID = UUID()
        let leftSurface = DocumentSurface()
        let rightSurface = DocumentSurface()
        let otherSurface = DocumentSurface()
        let split = NSSplitView()
        split.isVertical = true
        split.addArrangedSubview(leftSurface)
        split.addArrangedSubview(rightSurface)
        let window = NSWindow(contentRect: CGRect(x: 20, y: 20, width: 1000, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let otherWindow = NSWindow(contentRect: CGRect(x: 60, y: 60, width: 680, height: 510),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        otherWindow.isReleasedWhenClosed = false
        defer { window.contentView = nil; otherWindow.contentView = nil; window.close(); otherWindow.close() }
        window.contentView = split
        otherWindow.contentView = otherSurface
        window.orderBack(nil)
        otherWindow.orderBack(nil)
        split.adjustSubviews()
        try await mount(left, in: leftHost, surface: leftSurface, identity: leftID)
        try await mount(right, in: rightHost, surface: rightSurface, identity: rightID)
        let leftView = try XCTUnwrap(left.view)
        let rightView = try XCTUnwrap(right.view)
        XCTAssertFalse(leftView === rightView)
        XCTAssertTrue(leftView.window === window)
        XCTAssertTrue(rightView.window === window)
        XCTAssertEqual(leftView.document?.pageCount, 3)
        XCTAssertEqual(rightView.document?.pageCount, 180)
        right.stepPage(true)
        right.zoom(.increase)
        let zoom = rightView.scaleFactor
        let previousPage = right.page
        left.presentFind()
        left.query = "SEARCH-NEEDLE"
        right.presentFind()
        right.query = "BETA-NEEDLE"
        try await wait { left.matches.count == 3 && right.matches.count == 180 }

        try await mount(right, in: otherHost, surface: otherSurface, identity: otherID)
        rightHost.unmount(rightID)
        let movedView = try XCTUnwrap(right.view)
        XCTAssertFalse(movedView === rightView)
        XCTAssertTrue(movedView.window === otherWindow)
        XCTAssertNil(rightView.document)
        XCTAssertTrue(rightSurface.subviews.isEmpty)
        XCTAssertEqual(right.page, previousPage)
        XCTAssertEqual(movedView.scaleFactor, zoom, accuracy: 0.001)
        XCTAssertFalse(right.showsFind)
        XCTAssertTrue(left.view === leftView)
        XCTAssertEqual(left.matches.count, 3)
        XCTAssertTrue(leftView.window === window)
        window.close()
        leftHost.unmount(leftID)
        XCTAssertTrue(right.view === movedView)
        XCTAssertEqual(movedView.document?.pageCount, 180)
    }

    func testClosingFilesClearsTheBoundedPaneAndTeardownReleasesNativeObjects() async throws {
        final class RetiredPDF {
            weak var view: PDFView?
            weak var document: PDFDocument?
            init(_ view: PDFView) { self.view = view; document = view.document }
        }
        var retired: [RetiredPDF] = []
        var host: PDFPaneHost? = PDFPaneHost()
        let surface = DocumentSurface()
        let bounds = CGRect(x: 0, y: 0, width: 720, height: 500)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = surface
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        for name in ["document.pdf", "PDF/race.pdf", "document.pdf", "PDF/race.pdf"] {
            let file = await load(fixture(name))
            file.prepareDocumentPreview()
            let preview = try XCTUnwrap(file.pdfPreview)
            try await mount(preview, in: host!, surface: surface, identity: UUID())
            let view = try XCTUnwrap(preview.view)
            view.layoutSubtreeIfNeeded()
            try await wait { view.visiblePages.contains { $0.document === view.document } }
            if let existing = retired.first?.view { XCTAssertTrue(existing === view) }
            retired.append(RetiredPDF(view))
            file.retireContent()
            XCTAssertNil(file.pdfPreview)
            XCTAssertNil(preview.document)
            XCTAssertNil(view.document)
            XCTAssertNil(view.currentSelection)
            XCTAssertNil(view.openLink)
            XCTAssertTrue(surface.subviews.isEmpty)
        }
        XCTAssertNotNil(retired.first?.view, "The still-live pane can reuse one empty host")
        window.contentView = nil
        window.close()
        host = nil
        // PDFKit may finish its own visible-page analysis after Bailey has released its bindings.
        try await wait(seconds: 85) { retired.allSatisfy { $0.view == nil && $0.document == nil } }
    }

    func testNativeFindCancelsRapidRepeatedQueriesAndWraps() async throws {
        let file = await load(fixture("PDF/race.pdf"))
        defer { file.retireContent() }
        let owner = try await makePreview(file)
        let document = try XCTUnwrap(owner.view?.document)
        owner.presentFind()
        owner.query = "BETA-NEEDLE"
        try await wait { document.isFinding }
        XCTAssertTrue(owner.matches.isEmpty, "Partial native matches are not published")
        owner.query = "ALPHA-NEEDLE"
        owner.query = "BETA-NEEDLE"
        try await wait { owner.matches.count == 180 && !owner.isSearching }
        XCTAssertTrue(owner.matches.allSatisfy { $0.string == "BETA-NEEDLE" })
        owner.navigateMatch(false)
        XCTAssertEqual(owner.activeMatch, 179)
        owner.navigateMatch(true)
        XCTAssertEqual(owner.activeMatch, 0)
        owner.query = "absent-search-token"
        owner.dismissFind()
        XCTAssertTrue(owner.matches.isEmpty)
        XCTAssertEqual(owner.findCount, "")
        file.retireContent()
        XCTAssertNil(owner.document)
    }

    func testImageOnlyPDFIsReadableAndReportsNoSearchableText() async throws {
        let image = NSImage(size: CGSize(width: 400, height: 600), flipped: false) { rect in
            NSColor.magenta.setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        let document = PDFDocument()
        document.insert(try XCTUnwrap(PDFPage(image: image)), at: 0)
        let data = try XCTUnwrap(document.dataRepresentation())
        try PDFPreviewPolicy.verify(data)
        let preview = PDFDocumentPreview(data: data)
        defer { preview.retire() }
        try await mount(preview, in: pane, surface: paneSurface, identity: paneIdentity)
        XCTAssertEqual(preview.pageCount, 1)
        XCTAssertEqual(preview.document?.page(at: 0)?.numberOfCharacters, 0)
        preview.presentFind()
        preview.query = "text"
        try await wait { preview.hasSearchableText == false }
        XCTAssertTrue(preview.matches.isEmpty)
        XCTAssertFalse(preview.findCount.isEmpty)
    }

    func testDarkPaneReadsRotatedTextAndLandscapeScannedPageInTheSamePDF() async throws {
        let source = try Data(contentsOf: fixture("document.pdf"))
        let combined = try XCTUnwrap(PDFDocument(data: source))
        let cover = try XCTUnwrap(combined.page(at: 0))
        cover.rotation = 90
        let image = NSImage(size: CGSize(width: 640, height: 300), flipped: false) { rect in
            NSColor.cyan.setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        combined.insert(try XCTUnwrap(PDFPage(image: image)), at: 1)
        let data = try XCTUnwrap(combined.dataRepresentation())
        try PDFPreviewPolicy.verify(data)

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 710, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = paneSurface
        window.orderBack(nil)
        let preview = PDFDocumentPreview(data: data)
        defer { preview.retire(); window.contentView = nil; window.close() }
        try await mount(preview, in: pane, surface: paneSurface, identity: paneIdentity)
        let view = try XCTUnwrap(preview.view)
        XCTAssertEqual(view.currentPage?.rotation, 90)
        let extracted = try XCTUnwrap(view.currentPage?.string)
        // PDFKit rewrites this generated mixed fixture with compatibility ideographs.
        XCTAssertTrue(extracted.precomposedStringWithCompatibilityMapping.contains("中文正文"))
        preview.stepPage(true)
        XCTAssertEqual(preview.page, 2)
        let scan = try XCTUnwrap(view.currentPage)
        XCTAssertEqual(scan.numberOfCharacters, 0)
        XCTAssertGreaterThan(scan.bounds(for: .cropBox).width, scan.bounds(for: .cropBox).height)
        XCTAssertFalse(view.convert(scan.bounds(for: .cropBox), from: scan).isEmpty)
        preview.presentFind()
        preview.query = "SEARCH-NEEDLE"
        try await wait { preview.matches.count == 3 && !preview.isSearching }
        XCTAssertTrue(preview.matches.allSatisfy { !$0.pages.contains { $0 === scan } })
        XCTAssertEqual(try Data(contentsOf: fixture("document.pdf")), source)
    }

    func testCopyRestrictedPDFCanFindWithoutSelectingOrWritingPasteboard() async throws {
        let file = await load(fixture("no-copy.pdf"))
        defer { file.retireContent() }
        let preview = try await makePreview(file)
        let view = try XCTUnwrap(preview.view)
        XCTAssertFalse(try XCTUnwrap(view.document).allowsCopying)
        preview.presentFind()
        preview.query = "SEARCH-NEEDLE"
        try await wait { preview.matches.count == 3 }
        preview.navigateMatch(true)
        XCTAssertNil(view.currentSelection)
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount
        view.copy(nil)
        XCTAssertEqual(pasteboard.changeCount, changeCount)
    }

    func testConnectedAndAutomaticActionsAreRefusedBeforeMount() async throws {
        let controls = try Data(contentsOf: fixture("PDF/link-controls.pdf"))
        let safe = try await ReadOnlyDocument.decode(controls, path: "safe.PDF")
        XCTAssertEqual(safe?.kind, .pdf)
        for name in ["document-action", "page-action", "chained-action", "embedded-files", "form-extra-action"] {
            let file = await load(fixture("PDF/\(name).pdf"))
            defer { file.retireContent() }
            guard case .unavailable = file.content else { XCTFail("\(name) must fall back before mounting"); continue }
            file.prepareDocumentPreview()
            XCTAssertNil(file.pdfPreview)
            XCTAssertTrue(file.canOpenDocumentExternally)
        }
    }

    func testLockedCorruptFakeAndRemotePDFsRemainDifferentStates() async throws {
        let locked = await load(fixture("locked.pdf"))
        let remote = await load(fixture("document.pdf"), workspace: "ssh:pdf-test")
        defer { locked.retireContent(); remote.retireContent() }
        guard case .unavailable = locked.content, case .unavailable = remote.content else {
            return XCTFail("Cannot mount inaccessible PDFs")
        }
        XCTAssertTrue(locked.canOpenDocumentExternally)
        XCTAssertFalse(remote.canOpenDocumentExternally)
        do {
            _ = try await ReadOnlyDocument.decode(Data("%PDF-1.7\nno cross-reference".utf8), path: "broken.pdf")
            XCTFail("A PDF prefix is not a valid document")
        } catch { }
        let plain = try await ReadOnlyDocument.decode(Data("genuine text".utf8), path: "plain.pdf")
        XCTAssertNil(plain)
    }

    func testReloadKeepsSamePDFAndDoesNotDisplayAReplacedLockedDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("refresh.pdf")
        try FileManager.default.copyItem(at: fixture("document.pdf"), to: url)
        let file = await load(url)
        defer { file.retireContent() }
        let preview = try await makePreview(file)
        file.refreshWhenSelected()
        try? await file.waitForText()
        XCTAssertTrue(file.pdfPreview === preview)
        try Data(contentsOf: fixture("locked.pdf")).write(to: url, options: .atomic)
        file.refreshWhenSelected()
        try? await file.waitForText()
        guard case .unavailable = file.content else { return XCTFail("Locked replacement must not keep the old document") }
        XCTAssertNil(file.pdfPreview)
        XCTAssertNil(preview.document)
    }
}

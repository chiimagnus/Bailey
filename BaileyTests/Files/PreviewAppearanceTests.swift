import AppKit
import Quartz
import SwiftUI
import WebKit
import XCTest
@testable import Bailey

@MainActor
final class PreviewAppearanceTests: XCTestCase {
    @MainActor private struct Mount {
        let file: FileTab
        let window: NSWindow
        let host: NSHostingView<AnyView>

        func close() {
            window.contentView = nil
            file.retireContent()
            window.close()
        }

        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }

        func view<T: NSView>(_ type: T.Type, within root: NSView? = nil) -> T? {
            let root = root ?? host
            return (root as? T) ?? root.subviews.lazy.compactMap { view(type, within: $0) }.first
        }
    }

    private func mount(_ url: URL, previewOnly: Bool = true) -> Mount {
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let window = NSWindow(contentRect: .init(x: -950, y: -950, width: 650, height: 460),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: AnyView(
            FileViewerView(file: file, presentationWindow: { window }, rendersOnlyPreview: previewOnly)
                .background(Color(nsColor: Theme.terminal(dark: true).backgroundNSColor))
                .environment(\.colorScheme, .dark)
        ))
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        return Mount(file: file, window: window, host: host)
    }

    private func temporary(_ name: String, bytes: Data) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(name)
        try bytes.write(to: url)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return url
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/" + name)
    }

    private func wait(_ message: String, _ ready: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message, file: file, line: line)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func paints(_ view: NSView, color: NSColor, fraction: Double = 0.5) -> Bool {
        guard let expected = color.usingColorSpace(.sRGB), !view.bounds.isEmpty,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let image = bitmap.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let srgb = context.makeImage() else { return false }
        let normalized = NSBitmapImageRep(cgImage: srgb)
        var matched = 0, sampled = 0
        for y in stride(from: 4, to: normalized.pixelsHigh - 4, by: 16) {
            for x in stride(from: 4, to: normalized.pixelsWide - 4, by: 16) {
                sampled += 1
                if let pixel = normalized.colorAt(x: x, y: y),
                   pixel.alphaComponent > 0.95,
                   max(abs(pixel.redComponent - expected.redComponent),
                       abs(pixel.greenComponent - expected.greenComponent),
                       abs(pixel.blueComponent - expected.blueComponent)) < 0.035 {
                    matched += 1
                }
            }
        }
        return sampled > 0 && Double(matched) / Double(sampled) > fraction
    }

    func testMountedMarkdownKeepsWhitePaletteWithoutReparsingOrChangingSource() async throws {
        let settings = AppSettings.shared
        let previous = settings[keepLight: .markdown]
        let light = Theme.terminal(dark: false).name, dark = Theme.terminal(dark: true).name
        defer {
            settings[keepLight: .markdown] = previous
            Theme.reloadSelection(light: light, dark: dark)
        }
        settings[keepLight: .markdown] = false
        Theme.reloadSelection(light: "Rose Pine Dawn", dark: "Dracula")
        let bytes = Data("""
            # Heading

            A **paragraph** with [link](https://example.invalid) and `code`.

            | Name | Value |
            | --- | --- |
            | Alpha | 42 |

            ```swift
            let answer = 42
            ```

            $$
            E = mc^2
            $$

            """.utf8)
        let url = try temporary("Preview.md", bytes: bytes)
        let mounted = mount(url)
        defer { mounted.close() }
        try await wait("Mount Markdown reader") {
            mounted.layout()
            return mounted.file.markdownSnapshot != nil
        }
        try await wait("Dark reader must paint the workspace palette") {
            mounted.layout()
            return self.paints(mounted.host, color: Theme.terminal(dark: true).backgroundNSColor)
        }
        let snapshot = try XCTUnwrap(mounted.file.markdownSnapshot)
        let revision = mounted.file.textPreviewRequestID
        settings[keepLight: .markdown] = true
        try await wait("The actual Markdown reader must repaint white") {
            mounted.layout()
            return self.paints(mounted.host, color: .white)
        }
        XCTAssertTrue(paints(mounted.host, color: Theme.defaultLightDefinition.foregroundNSColor, fraction: 0.001))
        XCTAssertEqual(MarkdownReaderColors.theme(dark: true), Theme.defaultLightDefinition)
        XCTAssertTrue(mounted.file.markdownSnapshot === snapshot)
        XCTAssertEqual(mounted.file.textPreviewRequestID, revision)
        XCTAssertEqual(mounted.window.appearance?.name, .darkAqua)
        Theme.reloadSelection(light: "Alabaster", dark: Theme.defaultDarkThemeName)
        mounted.layout()
        XCTAssertTrue(paints(mounted.host, color: .white))
        settings[keepLight: .markdown] = false
        try await wait("Turning the preference off restores the current dark palette") {
            mounted.layout()
            return self.paints(mounted.host, color: Theme.terminal(dark: true).backgroundNSColor)
        }
        XCTAssertTrue(mounted.file.markdownSnapshot === snapshot)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testMountedSVGWhiteBackgroundPreservesTransparentArtworkAndZoom() async throws {
        let settings = AppSettings.shared
        let previous = settings[keepLight: .image]
        defer { settings[keepLight: .image] = previous }
        settings[keepLight: .image] = false
        let bytes = Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="300" height="200">
              <rect x="100" y="60" width="100" height="80" fill="black"/>
            </svg>
            """.utf8)
        let url = try temporary("Transparent.svg", bytes: bytes)
        let mounted = mount(url)
        defer { mounted.close() }
        try await wait("SVG native viewport must mount") {
            mounted.layout()
            return mounted.view(SVGPreviewScrollView.self)?.documentView != nil
        }
        let scroll = try XCTUnwrap(mounted.view(SVGPreviewScrollView.self))
        XCTAssertFalse(scroll.drawsBackground)
        scroll.setZoom(2, at: .init(x: 150, y: 100))
        let position = scroll.position
        let drawing = try XCTUnwrap(mounted.file.svgPreview?.drawing)
        settings[keepLight: .image] = true
        try await wait("Transparent SVG must actually paint black ink on white") {
            mounted.layout()
            return scroll.drawsBackground && self.paints(scroll, color: .white) &&
                self.paints(scroll, color: .black, fraction: 0.01)
        }
        XCTAssertTrue(mounted.view(SVGPreviewScrollView.self) === scroll)
        XCTAssertEqual(scroll.position, position)
        XCTAssertEqual(mounted.file.svgPreview?.drawing?.request, drawing.request)
        let raster = try SVGArtwork.render(bytes).image
        let bitmap = NSBitmapImageRep(cgImage: raster)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)).alphaComponent, 0)
        settings[keepLight: .image] = false
        try await wait("Turning the preference off restores transparency") {
            mounted.layout()
            return !scroll.drawsBackground
        }
        XCTAssertEqual(scroll.position, position)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testMountedImageAnnotationCanvasKeepsPixelsAndViewport() async throws {
        let settings = AppSettings.shared
        let previous = settings[keepLight: .image]
        defer { settings[keepLight: .image] = previous }
        settings[keepLight: .image] = false
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 100, y: 60, width: 100, height: 80))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let url = try temporary("Transparent.png", bytes: bytes)
        let mounted = mount(url, previewOnly: false)
        defer { mounted.close() }
        try await wait("Mount the real annotatable PNG") {
            mounted.layout()
            return mounted.file.annotationViewport?.hasLayout == true
        }
        let viewport = try XCTUnwrap(mounted.file.annotationViewport)
        let document = try XCTUnwrap(mounted.file.imageAnnotations)
        viewport.setZoom(.pixels(2), at: viewport.layout.viewportCenter)
        let position = viewport.storedPosition
        settings[keepLight: .image] = true
        try await wait("The annotation canvas must paint on white") {
            mounted.layout()
            return self.paints(mounted.host, color: .white) && self.paints(mounted.host, color: .black, fraction: 0.01)
        }
        XCTAssertTrue(mounted.file.annotationViewport === viewport)
        XCTAssertTrue(mounted.file.imageAnnotations === document)
        XCTAssertEqual(viewport.storedPosition, position)
        XCTAssertFalse(mounted.file.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testMountedXLSXRepaintsWhiteAndKeepsItsWorksheet() async throws {
        let settings = AppSettings.shared
        let previous = settings[keepLight: .table]
        defer { settings[keepLight: .table] = previous }
        settings[keepLight: .table] = false
        let mounted = mount(fixture("workbook-data.xlsx"))
        defer { mounted.close() }
        try await wait("Mount the XLSX worksheet") {
            mounted.layout()
            return mounted.file.xlsxDataPreview?.sheet != nil && mounted.file.xlsxDataPreview?.grid != nil
        }
        let data = try XCTUnwrap(mounted.file.xlsxDataPreview)
        let grid = try XCTUnwrap(data.grid)
        let sheet = data.sheet?.sheet
        let offset = grid.scrollView.contentView.bounds.origin
        settings[keepLight: .table] = true
        try await wait("The XLSX native grid must paint white") {
            mounted.layout()
            return self.paints(grid, color: .white)
        }
        XCTAssertTrue(data.grid === grid)
        XCTAssertEqual(data.sheet?.sheet, sheet)
        XCTAssertEqual(grid.scrollView.contentView.bounds.origin, offset)
        XCTAssertEqual(mounted.window.appearance?.name, .darkAqua)
        settings[keepLight: .table] = false
        try await wait("XLSX must return to the dark palette") {
            mounted.layout()
            return self.paints(grid, color: Theme.terminal(dark: true).backgroundNSColor)
        }
    }

    func testWordBackgroundChangesWithoutRestylingHTMLOrPowerPoint() async throws {
        let settings = AppSettings.shared
        let previous = PreviewAppearanceKind.allCases.map { ($0, settings[keepLight: $0]) }
        defer { for (kind, value) in previous { settings[keepLight: kind] = value } }
        for kind in PreviewAppearanceKind.allCases { settings[keepLight: kind] = false }
        let bytes = Data("""
            <!doctype html><meta name="color-scheme" content="light dark">
            <style>#authored{background:rgb(25,60,90)}</style>
            <p id="authored">Preserve authored colors.</p>
            """.utf8)
        let url = try temporary("Preview.html", bytes: bytes)
        let html = mount(url)
        defer { html.close() }
        let word = mount(fixture("document.docx"))
        defer { word.close() }
        let slides = mount(fixture("deck.pptx"))
        defer { slides.close() }
        try await wait("Mount HTML, Word and PowerPoint") {
            html.layout()
            word.layout()
            slides.layout()
            return html.file.htmlPreview?.webView.isLoading == false
                && html.file.htmlPreview?.webView.url != nil
                && word.file.wordPreview?.isReady == true
                && slides.view(QLPreviewView.self)?.previewItem != nil
        }
        let htmlView = try XCTUnwrap(html.file.htmlPreview?.webView)
        let wordView = try XCTUnwrap(word.view(WKWebView.self))
        let slideView = try XCTUnwrap(slides.view(QLPreviewView.self))
        let views: [NSView] = [htmlView, slideView]
        let appearances = views.map { $0.effectiveAppearance.name }
        let background = try await wordView.evaluateJavaScript(
            "getComputedStyle(document.querySelector('.docx-wrapper')).backgroundColor"
        ) as? String
        let reader = mount(fixture("document.pdf"))
        defer { reader.close() }
        try await wait("Mount PDF to observe the live preference change") {
            reader.layout()
            return reader.file.pdfPreview?.view?.document != nil
        }
        for kind in PreviewAppearanceKind.allCases { settings[keepLight: kind] = true }
        try await wait("Apply retained preferences without restyling authored documents") {
            reader.layout()
            html.layout()
            word.layout()
            slides.layout()
            return reader.file.pdfPreview?.view?.backgroundColor == .white
        }
        XCTAssertNil(htmlView.appearance)
        XCTAssertEqual(views.map { $0.effectiveAppearance.name }, appearances)
        XCTAssertTrue(html.file.htmlPreview?.webView === htmlView)
        XCTAssertTrue(word.view(WKWebView.self) === wordView)
        XCTAssertTrue(slides.view(QLPreviewView.self) === slideView)
        let authoredColor = try await htmlView.evaluateJavaScript(
            "getComputedStyle(document.getElementById('authored')).backgroundColor"
        ) as? String
        XCTAssertEqual(authoredColor, "rgb(25, 60, 90)")
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var white = false
        while !white && ContinuousClock.now < deadline {
            white = (try await wordView.evaluateJavaScript(
                "getComputedStyle(document.querySelector('.docx-wrapper')).backgroundColor"
            ) as? String) == "rgb(255, 255, 255)"
            if !white { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(white)
        XCTAssertEqual(wordView.appearance?.bestMatch(from: [.aqua, .darkAqua]), .aqua)
        settings[keepLight: .word] = false
        try await wait("Restore the Word appearance") {
            word.layout()
            return wordView.appearance == nil
        }
        let restoreDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        var restored = false
        while !restored && ContinuousClock.now < restoreDeadline {
            restored = (try await wordView.evaluateJavaScript(
                "getComputedStyle(document.querySelector('.docx-wrapper')).backgroundColor"
            ) as? String) == background
            if !restored { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(restored)
        XCTAssertTrue(word.view(WKWebView.self) === wordView)
        XCTAssertEqual(views.map { $0.effectiveAppearance.name }, appearances)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testMountedPDFRepaintsWithoutReplacingDocumentOrCurrentPage() async throws {
        let settings = AppSettings.shared
        let previous = settings[keepLight: .pdf]
        defer { settings[keepLight: .pdf] = previous }
        settings[keepLight: .pdf] = false
        let mounted = mount(fixture("document.pdf"))
        defer { mounted.close() }
        try await wait("Mount the PDFKit viewport") {
            mounted.layout()
            return mounted.file.pdfPreview?.view?.document != nil
        }
        let preview = try XCTUnwrap(mounted.file.pdfPreview)
        let view = try XCTUnwrap(preview.view)
        let document = try XCTUnwrap(view.document)
        let original = view.backgroundColor
        let page = view.currentPage
        let scale = view.scaleFactor
        settings[keepLight: .pdf] = true
        try await wait("PDF surrounds must be white") {
            mounted.layout()
            return view.backgroundColor == .white
        }
        XCTAssertTrue(preview.view === view)
        XCTAssertTrue(view.document === document)
        XCTAssertTrue(view.currentPage === page)
        XCTAssertEqual(view.scaleFactor, scale)
        settings[keepLight: .pdf] = false
        try await wait("PDF surroundings must restore their original color") {
            mounted.layout()
            return view.backgroundColor == original
        }
    }
}

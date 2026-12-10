import AppKit
import MermaidRender
import SwiftUI

nonisolated enum MarkdownMermaid {
    @MainActor static func theme(dark: Bool) -> DiagramTheme {
        let palette = MarkdownReaderColors.theme(dark: dark)
        return DiagramTheme(
            ink: palette.foregroundNSColor,
            secondaryTextColor: palette.surfaceNSColor(elevation: 0.75),
            tertiaryTextColor: palette.surfaceNSColor(elevation: 0.55),
            canvas: palette.backgroundNSColor,
            accent: palette.accentNSColor,
            hairline: palette.surfaceNSColor(elevation: 0.21),
            prefersDark: dark,
            palette: [4, 2, 3, 1, 6, 5].map { palette.paletteNSColor($0) ?? palette.accentNSColor }
        )
    }

    @concurrent static func image(_ source: String, theme: DiagramTheme) async -> sending NSImage? {
        guard !Task.isCancelled else { return nil }
        // MermaidKit owns the parser and layout bounds. The native image has
        // no mechanism for executing source directives or navigating URLs.
        let image = await MermaidRenderer.renderImage(source: source, theme: theme)
        return Task.isCancelled ? nil : image
    }
}

struct MarkdownMermaidView: View {
    let source: String
    let line: Int
    var sourceRange: NSRange? = nil
    @Environment(\.colorScheme) private var colorScheme
    private struct Request: Hashable {
        let source: String
        let theme: String
    }
    @State private var result: (request: Request, image: NSImage?)?
    @State private var inspecting = false

    var body: some View {
        let theme = MarkdownMermaid.theme(dark: colorScheme == .dark)
        let request = Request(source: source, theme: theme.fingerprint)
        let current = result.flatMap { $0.request == request ? $0 : nil }
        Group {
            if let image = current?.image {
                Button { inspecting = true } label: {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: image.size.width)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .tooltip(String(localized: "Inspect diagram", table: "Editor"))
                .accessibilityLabel(Text("Mermaid diagram"))
                .accessibilityIdentifier("bailey.markdown.mermaid")
            } else if current != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Label {
                        Text("Could not render Mermaid at line \(line).", tableName: "Editor")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                        .foregroundStyle(.secondary)
                    MarkdownHorizontalScroll {
                        MarkdownFindFallbackText(text: source, source: sourceRange)
                            .panelFont(size: 13, design: .monospaced)
                            .pointerStyle(.horizontalText)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .modifier(MarkdownFindFallbackReport(source: sourceRange, text: current?.image == nil ? source : nil,
                                             resolved: current != nil))
        .sheet(isPresented: $inspecting) {
            if let poster = current?.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                ImageInspector(image: RasterPreview(
                    poster: poster, pixelSize: CGSize(width: poster.width, height: poster.height)
                ), showsCloseButton: true)
                    .systemPresentationTypography()
                    .frame(minWidth: 360, minHeight: 280)
            }
        }
        .task(id: request) {
            let image = await MarkdownMermaid.image(source, theme: theme)
            guard !Task.isCancelled else { return }
            result = (request, image)
        }
    }
}

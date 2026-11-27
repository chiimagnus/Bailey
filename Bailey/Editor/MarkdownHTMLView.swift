import SwiftUI

@Observable
@MainActor
final class MarkdownDetailsState {
    var expanded: [String: Bool] = [:]

    func isExpanded(_ path: [Int], initiallyOpen: Bool) -> Bool {
        expanded[MarkdownHTML.detailKey(path)] ?? initiallyOpen
    }

    func toggle(_ path: [Int], initiallyOpen: Bool) {
        let key = MarkdownHTML.detailKey(path)
        expanded[key] = !(expanded[key] ?? initiallyOpen)
    }
}

struct MarkdownHTMLContent: View {
    let nodes: [MarkdownHTML]
    let resource: PreviewResource
    let assetRefresh: UInt
    var selectionPath: [Int] = []
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.panelFontScale) private var fontScale

    var body: some View {
        let layoutNodes = MarkdownHTML.groupedForPresentation(nodes)
        ForEach(layoutNodes.indices, id: \.self) { index in
            switch layoutNodes[index] {
            case .text(let text, _):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    inlineText([layoutNodes[index]]).pointerStyle(.horizontalText)
                }
            case .inline(let children):
                nativeInline(children).pointerStyle(.horizontalText)
            case .paragraph(let children):
                if MarkdownHTML.isInline(children) {
                    inlineText(children).pointerStyle(.horizontalText)
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        MarkdownHTMLContent(nodes: children, resource: resource,
                                            assetRefresh: assetRefresh, selectionPath: selectionPath + [index])
                    }
                }
            case .preformatted(let children):
                ScrollView(.horizontal) {
                    if MarkdownHTML.isInline(children) {
                        inlineText(children)
                            .fontDesign(.monospaced)
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        MarkdownHTMLContent(nodes: children, resource: resource,
                                            assetRefresh: assetRefresh, selectionPath: selectionPath + [index])
                            .fontDesign(.monospaced)
                    }
                }
                .pointerStyle(.horizontalText)
            case .quote(let children):
                HStack(alignment: .top, spacing: 0) {
                    MarkdownReaderColors.border(dark: colorScheme == .dark).frame(width: 4)
                    MarkdownHTMLContent(nodes: children, resource: resource,
                                        assetRefresh: assetRefresh, selectionPath: selectionPath + [index])
                        .foregroundStyle(MarkdownReaderColors.secondary(dark: colorScheme == .dark))
                        .padding(.leading, 16)
                }
                .fixedSize(horizontal: false, vertical: true)
            case .lineBreak:
                Text(verbatim: "\n")
            case .image(let url, let alt, let width, let height, let source):
                MarkdownHTMLImage(source: .file(url), alt: alt, resource: resource,
                                  width: width, height: height, assetRefresh: assetRefresh)
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
            case .svg(let xml, let alt, let source):
                MarkdownHTMLImage(source: .svg(xml), alt: alt, resource: resource)
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
            case .table(let rows):
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                        ForEach(rows.indices, id: \.self) { row in
                            GridRow {
                                ForEach(rows[row].cells.indices, id: \.self) { column in
                                    let cell = rows[row].cells[column]
                                    Group {
                                        if MarkdownHTML.isInline(cell.nodes) {
                                            inlineText(cell.nodes)
                                        } else {
                                            MarkdownHTMLContent(nodes: cell.nodes, resource: resource,
                                                                assetRefresh: assetRefresh,
                                                                selectionPath: selectionPath + [index, row, column])
                                        }
                                    }
                                    .fontWeight(cell.isHeader ? .semibold : .regular)
                                    .monospacedDigit()
                                    .accessibilityAddTraits(cell.isHeader ? .isHeader : [])
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .overlay(alignment: .trailing) {
                                        MarkdownReaderColors.border(dark: colorScheme == .dark)
                                            .frame(width: 1)
                                    }
                                }
                            }
                            .background(rows[row].shaded
                                ? MarkdownReaderColors.muted(dark: colorScheme == .dark)
                                : MarkdownReaderColors.background(dark: colorScheme == .dark))
                            .overlay(alignment: .bottom) {
                                MarkdownReaderColors.border(dark: colorScheme == .dark)
                                    .frame(height: 1)
                            }
                        }
                    }
                    .border(MarkdownReaderColors.border(dark: colorScheme == .dark), width: 1)
                    .pointerStyle(.horizontalText)
                }
            case .heading(let level, let children):
                VStack(alignment: .leading, spacing: 8) {
                    Group {
                        if MarkdownHTML.isInline(children) {
                            inlineText(children)
                        } else {
                            MarkdownHTMLContent(nodes: children, resource: resource,
                                                assetRefresh: assetRefresh,
                                                selectionPath: selectionPath + [index])
                        }
                    }
                    .font(.system(size: [32, 24, 20, 16, 14, 13.6][max(1, min(level, 6)) - 1] * fontScale,
                                  weight: .semibold))
                    .foregroundStyle(level == 6
                        ? MarkdownReaderColors.secondary(dark: colorScheme == .dark)
                        : MarkdownReaderColors.text(dark: colorScheme == .dark))
                    .pointerStyle(.horizontalText)
                    if level <= 2 {
                        Divider().overlay(MarkdownReaderColors.border(dark: colorScheme == .dark))
                    }
                }
                .padding(.top, 8)
            case .list(let ordered, let start, let items):
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items.indices, id: \.self) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(ordered ? "\(start + item)." : "•")
                                .frame(width: 24 * fontScale, alignment: .trailing)
                            if MarkdownHTML.isInline(items[item]) {
                                inlineText(items[item]).pointerStyle(.horizontalText)
                            } else {
                                MarkdownHTMLContent(nodes: items[item], resource: resource,
                                                    assetRefresh: assetRefresh,
                                                    selectionPath: selectionPath + [index, item])
                            }
                        }
                    }
                }
                .padding(.leading, 8)
            case .horizontalRule:
                Divider().overlay(MarkdownReaderColors.border(dark: colorScheme == .dark))
            case .media(let url, let video, let source):
                MarkdownMediaView(url: url, video: video, resource: resource).id(url)
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
            case .details(let label, let children, let open):
                MarkdownHTMLDetails(label: label, children: children, initiallyOpen: open,
                                    resource: resource, assetRefresh: assetRefresh,
                                    selectionPath: selectionPath + [index])
            case .link(let url, let children, let source):
                if MarkdownHTML.isInline(children) {
                    inlineText([.link(url, children, source: source)])
                        .tint(MarkdownReaderColors.link(dark: colorScheme == .dark))
                        .pointerStyle(.horizontalText)
                } else {
                    Button { openURL(url) } label: {
                        MarkdownHTMLContent(nodes: children, resource: resource,
                                            assetRefresh: assetRefresh, selectionPath: selectionPath + [index])
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .foregroundStyle(MarkdownReaderColors.link(dark: colorScheme == .dark))
                }
            case .format(let children, let style):
                if MarkdownHTML.isInline(children) {
                    inlineText([layoutNodes[index]]).pointerStyle(.horizontalText)
                } else {
                    MarkdownHTMLContent(nodes: children, resource: resource,
                                        assetRefresh: assetRefresh, selectionPath: selectionPath + [index])
                        .fontWeight(style == .bold ? .bold : nil)
                        .italic(style == .italic)
                        .strikethrough(style == .strikethrough)
                        .fontDesign(style == .monospaced ? .monospaced : nil)
                }
            }
        }
    }

    @ViewBuilder
    private func inlineText(_ nodes: [MarkdownHTML]) -> some View {
        if let inline = MarkdownHTML.nativeInline(nodes) {
            nativeInline(inline)
        }
    }

    @ViewBuilder
    private func nativeInline(_ inline: [MarkdownInline]) -> some View {
        if MarkdownMixedParagraph.containsEmbedded(inline) {
            MarkdownMixedParagraph(inline: inline, resource: resource, assetRefresh: assetRefresh)
        } else {
            MarkdownNativeText.make(inline, fontScale: fontScale)
        }
    }
}

private struct MarkdownHTMLDetails: View {
    let label: String
    let children: [MarkdownHTML]
    let initiallyOpen: Bool
    let resource: PreviewResource
    let assetRefresh: UInt
    let selectionPath: [Int]
    @Environment(MarkdownDetailsState.self) private var disclosure

    private var expanded: Bool {
        disclosure.isExpanded(selectionPath, initiallyOpen: initiallyOpen)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button { disclosure.toggle(selectionPath, initiallyOpen: initiallyOpen) } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "arrowtriangle.down.fill" : "arrowtriangle.right.fill")
                        .font(.system(size: 9))
                        .frame(width: 12)
                    Text(verbatim: label)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .accessibilityIdentifier("bailey.markdown.details")
            if expanded {
                MarkdownHTMLContent(nodes: children, resource: resource,
                                    assetRefresh: assetRefresh, selectionPath: selectionPath)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownHTMLImage: View {
    enum Source: Hashable {
        case file(URL)
        case svg(String)
    }
    private struct Request: Hashable {
        let source: Source
        let assetRefresh: UInt
    }

    let source: Source
    let alt: String
    let resource: PreviewResource
    var width: Int? = nil
    var height: Int? = nil
    var assetRefresh: UInt = 0
    @State private var picture: MarkdownPicture?
    @State private var loaded = false

    var body: some View {
        Group {
            if loaded {
                MarkdownNativeImage(
                    picture: picture, alt: alt,
                    url: { if case .file(let url) = source { return url }; return nil }(),
                    width: width.map(CGFloat.init), height: height.map(CGFloat.init)
                )
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: Request(source: source, assetRefresh: assetRefresh)) {
            loaded = false
            picture = nil
            let decoded: MarkdownPicture?
            switch source {
            case .file(let url):
                decoded = try? await resource.picture(url)
            case .svg(let xml):
                decoded = try? await Self.svgPicture(xml)
            }
            guard !Task.isCancelled else { return }
            picture = decoded
            loaded = true
        }
    }

    @concurrent private static func svgPicture(_ xml: String) async throws -> MarkdownPicture {
        let raster = try SVGArtwork.render(Data(xml.utf8))
        return MarkdownPicture(poster: raster.image, pointSize: raster.pointSize)
    }
}

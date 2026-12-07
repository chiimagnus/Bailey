import SwiftUI

@Observable
@MainActor
final class MarkdownDetailsState {
    private(set) var expanded: [MarkdownHTML.DetailIdentity: Bool] = [:]

    func isExpanded(_ identity: MarkdownHTML.DetailIdentity, initiallyOpen: Bool) -> Bool {
        expanded[identity] ?? initiallyOpen
    }

    func toggle(_ identity: MarkdownHTML.DetailIdentity, initiallyOpen: Bool) {
        if expanded.removeValue(forKey: identity) == nil {
            expanded[identity] = !initiallyOpen
        }
    }

    func move(by editing: NSRange, delta: Int) {
        guard !expanded.isEmpty else { return }
        expanded = Dictionary(uniqueKeysWithValues: expanded.compactMap { identity, open in
            identity.moved(by: editing, delta: delta).map { ($0, open) }
        })
    }

    func reconcile(with document: MarkdownDocument) {
        guard !expanded.isEmpty else { return }
        let identities = document.detailIdentities
        expanded = expanded.filter { identities.contains($0.key) }
    }

    func reset() { expanded.removeAll() }
}

private struct MarkdownHeadingNamesKey: EnvironmentKey {
    static let defaultValue: [Int: String] = [:]
}

private struct MarkdownFootnoteFragmentsKey: EnvironmentKey {
    static let defaultValue: [MarkdownFootnoteAnchor: String] = [:]
}

private struct MarkdownCanToggleDetailsKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Bool)? = nil
}

extension EnvironmentValues {
    var markdownHeadingNames: [Int: String] {
        get { self[MarkdownHeadingNamesKey.self] }
        set { self[MarkdownHeadingNamesKey.self] = newValue }
    }

    var markdownFootnoteFragments: [MarkdownFootnoteAnchor: String] {
        get { self[MarkdownFootnoteFragmentsKey.self] }
        set { self[MarkdownFootnoteFragmentsKey.self] = newValue }
    }

    var markdownCanToggleDetails: (@MainActor () -> Bool)? {
        get { self[MarkdownCanToggleDetailsKey.self] }
        set { self[MarkdownCanToggleDetailsKey.self] = newValue }
    }
}

struct MarkdownHTMLContent: View {
    let nodes: [MarkdownHTML]
    let resource: PreviewResource
    var linkTarget: URL? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelFontScale) private var fontScale
    @Environment(\.markdownFootnoteFragments) private var footnoteFragments

    var body: some View {
        let layoutNodes = MarkdownHTML.groupedForPresentation(nodes)
        ForEach(layoutNodes.indices, id: \.self) { index in
            switch layoutNodes[index] {
            case .text(let text, let source):
                nativeInline([.text(text, source: source)]).pointerStyle(.horizontalText)
            case .inline(let children):
                nativeInline(children).pointerStyle(.horizontalText)
            case .markdown(let block):
                MarkdownNativeBlockView(block: block, resource: resource)
            case .paragraph(let children):
                if let inline = MarkdownHTML.nativeInline(children) {
                    nativeInline(inline).pointerStyle(.horizontalText)
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        MarkdownHTMLContent(nodes: children, resource: resource,
                                            linkTarget: linkTarget)
                    }
                }
            case .preformatted(let children):
                MarkdownHorizontalScroll {
                    if let inline = MarkdownHTML.nativeInline(children) {
                        nativeInline(inline)
                            .fontDesign(.monospaced)
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        MarkdownHTMLContent(nodes: children, resource: resource,
                                            linkTarget: linkTarget)
                            .fontDesign(.monospaced)
                    }
                }
                .pointerStyle(.horizontalText)
            case .quote(let children):
                HStack(alignment: .top, spacing: 0) {
                    MarkdownReaderColors.border(dark: colorScheme == .dark).frame(width: 4)
                    MarkdownHTMLContent(nodes: children, resource: resource,
                                        linkTarget: linkTarget)
                        .foregroundStyle(MarkdownReaderColors.secondary(dark: colorScheme == .dark))
                        .padding(.leading, 16)
                }
                .fixedSize(horizontal: false, vertical: true)
            case .definition(let children, let term):
                inlineOrBlock(children)
                    .fontWeight(term ? .semibold : nil)
                    .italic(term)
                    .padding(.leading, term ? 0 : 16 * fontScale)
                    .pointerStyle(.horizontalText)
            case .lineBreak:
                Text(verbatim: "\n")
            case .image(let image):
                let appearanceDependent = image.url(dark: true) != image.url(dark: false)
                if let url = image.url(dark: colorScheme == .dark) {
                    MarkdownResourceImage(url: url, alt: image.alt, resource: resource,
                                          width: image.width.map(CGFloat.init), height: image.height.map(CGFloat.init),
                                          sourceRange: image.source, link: linkTarget, appearanceDependent: appearanceDependent)
                } else {
                    MarkdownNativeImage(picture: nil, alt: image.alt, url: nil, link: linkTarget, sourceRange: image.source,
                                        fallbackDark: appearanceDependent ? colorScheme == .dark : nil)
                        .modifier(MarkdownEmbeddedSourceMapping(source: image.source))
                }
            case .svg(let xml, let alt, let source):
                MarkdownInlineSVG(xml: xml, alt: alt, link: linkTarget, sourceRange: source)
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
            case .table(let caption, let rows):
                MarkdownHorizontalScroll { width in
                    VStack(alignment: .center, spacing: 6) {
                        if !caption.isEmpty {
                            inlineOrBlock(caption).frame(maxWidth: width)
                        }
                        MarkdownTableLayout(rows: rows, availableWidth: width, minimumColumnWidth: 64 * fontScale) {
                            ForEach(rows.indices, id: \.self) { row in
                                ForEach(rows[row].cells.indices, id: \.self) { column in
                                    let cell = rows[row].cells[column]
                                    inlineOrBlock(cell.nodes)
                                        .fontWeight(cell.isHeader ? .semibold : .regular)
                                        .monospacedDigit()
                                        .multilineTextAlignment(cell.alignment.textAlignment)
                                        .accessibilityAddTraits(cell.isHeader ? .isHeader : [])
                                        .padding(.horizontal, 13 * fontScale)
                                        .padding(.vertical, 6 * fontScale)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: cell.alignment.viewAlignment)
                                        .background(rows[row].shaded
                                            ? MarkdownReaderColors.muted(dark: colorScheme == .dark)
                                            : MarkdownReaderColors.background(dark: colorScheme == .dark))
                                        .overlay(alignment: .trailing) {
                                            MarkdownReaderColors.border(dark: colorScheme == .dark).frame(width: 1)
                                        }
                                        .overlay(alignment: .bottom) {
                                            MarkdownReaderColors.border(dark: colorScheme == .dark).frame(height: 1)
                                        }
                                }
                            }
                        }
                        .border(MarkdownReaderColors.border(dark: colorScheme == .dark), width: 1)
                    }
                    .pointerStyle(.horizontalText)
                }
            case .anchor(_, let source):
                Color.clear.frame(width: 1, height: 1)
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            case .heading(let level, let children, let source):
                if let inline = MarkdownHTML.nativeInline(children) {
                    MarkdownNativeBlockView(block: .heading(level, inline, source: source),
                                            resource: resource)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        MarkdownHTMLContent(nodes: children, resource: resource,
                                            linkTarget: linkTarget)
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
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
                }
            case .list(let ordered, let start, let items):
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items.indices, id: \.self) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(ordered ? "\(start + item)." : "•")
                                .frame(width: 24 * fontScale, alignment: .trailing)
                            if let inline = MarkdownHTML.nativeInline(items[item]) {
                                nativeInline(inline).pointerStyle(.horizontalText)
                            } else {
                                MarkdownHTMLContent(nodes: items[item], resource: resource,
                                                    linkTarget: linkTarget)
                            }
                        }
                    }
                }
                .padding(.leading, 8)
            case .horizontalRule:
                Divider().overlay(MarkdownReaderColors.border(dark: colorScheme == .dark))
            case .media(let candidates, let video, let source):
                MarkdownMediaView(candidates: candidates, video: video, resource: resource)
                    .id(MarkdownMediaView.Identity(candidates: candidates, resource: resource))
                    .modifier(MarkdownEmbeddedSourceMapping(source: source))
            case .details(let label, let children, let open, let identity):
                MarkdownHTMLDetails(label: label, children: children, initiallyOpen: open, identity: identity,
                                    resource: resource,
                                    linkTarget: linkTarget)
            case .link(let url, let children, _):
                if let inline = MarkdownHTML.nativeInline([layoutNodes[index]]) {
                    nativeInline(inline)
                        .tint(MarkdownReaderColors.link(dark: colorScheme == .dark))
                        .pointerStyle(.horizontalText)
                } else {
                    MarkdownHTMLContent(nodes: children, resource: resource,
                                        linkTarget: url)
                        .foregroundStyle(MarkdownReaderColors.link(dark: colorScheme == .dark))
                }
            case .format(let children, let style):
                if let inline = MarkdownHTML.nativeInline([layoutNodes[index]]) {
                    nativeInline(inline).pointerStyle(.horizontalText)
                } else {
                    let content = MarkdownHTMLContent(nodes: children, resource: resource,
                                                      linkTarget: linkTarget)
                    switch style {
                    case .bold: content.fontWeight(.bold)
                    case .italic: content.italic()
                    case .strikethrough: content.strikethrough()
                    case .monospaced: content.fontDesign(.monospaced)
                    case .underline: content.underline()
                    default: content
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func inlineOrBlock(_ nodes: [MarkdownHTML]) -> some View {
        if let inline = MarkdownHTML.nativeInline(nodes) {
            nativeInline(inline)
        } else {
            MarkdownHTMLContent(nodes: nodes, resource: resource,
                                linkTarget: linkTarget)
        }
    }

    @ViewBuilder
    private func nativeInline(_ inline: [MarkdownInline]) -> some View {
        let effective = linkTarget.map { [MarkdownInline.link($0.relativeString, inline)] } ?? inline
        if MarkdownMixedParagraph.containsEmbedded(effective) {
            MarkdownMixedParagraph(inline: effective, resource: resource)
        } else {
            MarkdownNativeText.make(effective, fontScale: fontScale, fragments: footnoteFragments)
        }
    }
}

extension MarkdownColumnAlignment {
    var viewAlignment: Alignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

// SwiftUI Grid cannot span rows. Keep one native subview per real cell,
// measuring both axes against the same rectangular regions.
struct MarkdownTableLayout: Layout {
    private struct Region {
        let columns: Range<Int>
        let rows: Range<Int>
    }

    private let regions: [Region]
    private let columnCount: Int
    private let rowCount: Int
    private let availableWidth: CGFloat?
    private let minimumColumnWidth: CGFloat

    init(columns: Int, rows: Int, availableWidth: CGFloat? = nil, minimumColumnWidth: CGFloat = 64) {
        columnCount = columns
        rowCount = rows
        self.availableWidth = availableWidth
        self.minimumColumnWidth = minimumColumnWidth
        regions = (0..<rows).flatMap { row in
            (0..<columns).map { column in Region(columns: column..<(column + 1), rows: row..<(row + 1)) }
        }
    }

    init(rows: [MarkdownHTML.TableRow], availableWidth: CGFloat? = nil, minimumColumnWidth: CGFloat = 64) {
        rowCount = rows.count
        self.availableWidth = availableWidth
        self.minimumColumnWidth = minimumColumnWidth
        let cells = rows.enumerated().flatMap { row, value in
            value.cells.map { cell in
                Region(columns: cell.columns, rows: row..<(row + cell.rowSpan))
            }
        }
        // Compress unused logical tracks; a large span never creates thousands
        // of placeholder views or width entries.
        let edges = Set(cells.flatMap { [$0.columns.lowerBound, $0.columns.upperBound] }).sorted()
        let index = Dictionary(uniqueKeysWithValues: edges.enumerated().map { ($0.element, $0.offset) })
        columnCount = max(0, edges.count - 1)
        regions = cells.map {
            Region(columns: index[$0.columns.lowerBound, default: 0]..<index[$0.columns.upperBound, default: 0],
                   rows: $0.rows)
        }
    }

    func makeCache(subviews: Subviews) -> [CGRect] { [] }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGRect]) -> CGSize {
        func tracks(_ spans: [Range<Int>], count: Int, lengths: [CGFloat]) -> [CGFloat] {
            var sizes = Array(repeating: CGFloat.zero, count: count)
            for index in spans.indices.sorted(by: { spans[$0].count < spans[$1].count }) {
                let span = spans[index]
                let deficit = lengths[index] - sizes[span].reduce(0, +)
                if deficit > 0 {
                    let extra = deficit / CGFloat(span.count)
                    for track in span { sizes[track] += extra }
                }
            }
            return sizes.reduce(into: [CGFloat.zero]) { result, size in
                result.append((result.last ?? 0) + size)
            }
        }

        let natural = tracks(regions.map(\.columns), count: columnCount,
                             lengths: subviews.map { $0.sizeThatFits(.unspecified).width })
        let ideal = (0..<columnCount).map { max(minimumColumnWidth, natural[$0 + 1] - natural[$0]) }
        let minimumWidth = CGFloat(columnCount) * minimumColumnWidth
        let idealWidth = ideal.reduce(0, +)
        let width = max(minimumWidth, min(availableWidth ?? proposal.width ?? idealWidth, idealWidth))
        // Keep naturally narrow columns intact before sharing the remaining
        // width. A single long link or media cell must not starve its neighbors.
        var cap = CGFloat.infinity
        if width == minimumWidth {
            cap = minimumColumnWidth
        } else if width < idealWidth {
            var remaining = width
            for (index, preferred) in ideal.sorted().enumerated() {
                let share = remaining / CGFloat(columnCount - index)
                if preferred >= share {
                    cap = max(minimumColumnWidth, share)
                    break
                }
                remaining -= preferred
            }
        }
        let x = ideal.reduce(into: [CGFloat.zero]) { edges, value in
            edges.append(edges.last! + min(value, cap))
        }
        let widths = regions.map { x[$0.columns.upperBound] - x[$0.columns.lowerBound] }
        let y = tracks(regions.map(\.rows), count: rowCount, lengths: subviews.indices.map {
            subviews[$0].sizeThatFits(ProposedViewSize(width: widths[$0], height: nil)).height
        })
        cache = regions.enumerated().map { index, region in
            CGRect(x: x[region.columns.lowerBound], y: y[region.rows.lowerBound],
                   width: widths[index], height: y[region.rows.upperBound] - y[region.rows.lowerBound])
        }
        return CGSize(width: x.last ?? 0, height: y.last ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGRect]) {
        _ = sizeThatFits(proposal: ProposedViewSize(bounds.size), subviews: subviews, cache: &cache)
        for index in subviews.indices {
            let frame = cache[index]
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                 anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

private struct MarkdownHTMLDetails: View {
    let label: [MarkdownHTML]
    let children: [MarkdownHTML]
    let initiallyOpen: Bool
    let identity: MarkdownHTML.DetailIdentity
    let resource: PreviewResource
    var linkTarget: URL? = nil
    @Environment(MarkdownDetailsState.self) private var disclosure
    @Environment(\.markdownCanToggleDetails) private var canToggle
    @Environment(\.panelFontScale) private var fontScale
    @Environment(\.markdownFootnoteFragments) private var footnoteFragments

    private var expanded: Bool {
        disclosure.isExpanded(identity, initiallyOpen: initiallyOpen)
    }

    private var indicator: some View {
        Image(systemName: expanded ? "arrowtriangle.down.fill" : "arrowtriangle.right.fill")
            .font(.system(size: 9))
            .frame(width: 12)
            .accessibilityHidden(true)
    }

    private func toggle<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Button(action: {
            guard canToggle?() != false else { return }
            disclosure.toggle(identity, initiallyOpen: initiallyOpen)
        }, label: label)
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .accessibilityLabel(MarkdownSelectionText.plainHTMLText(self.label))
            .accessibilityIdentifier("bailey.markdown.details")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let inline = MarkdownHTML.nativeInline(label), !MarkdownMixedParagraph.containsEmbedded(inline) {
                toggle {
                    HStack(spacing: 6) {
                        indicator
                        MarkdownNativeText.make(inline, fontScale: fontScale, fragments: footnoteFragments)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            } else {
                HStack(alignment: .top, spacing: 6) {
                    toggle { indicator }
                    MarkdownHTMLContent(nodes: label, resource: resource,
                                        linkTarget: linkTarget)
                }
            }
            if expanded {
                MarkdownHTMLContent(nodes: children, resource: resource,
                                    linkTarget: linkTarget)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownInlineSVG: View {
    let xml: String
    let alt: String
    var link: URL? = nil
    var sourceRange: NSRange? = nil
    @State private var picture: MarkdownPicture?
    @State private var loaded = false

    var body: some View {
        Group {
            if loaded {
                MarkdownNativeImage(picture: picture, alt: alt, url: nil, link: link, sourceRange: sourceRange)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: xml) {
            loaded = false
            picture = nil
            let decoded = try? await Self.svgPicture(xml)
            guard !Task.isCancelled else { return }
            picture = decoded
            loaded = true
        }
    }

    @concurrent private static func svgPicture(_ xml: String) async throws -> MarkdownPicture {
        try MarkdownPicture.decode(Data(xml.utf8))
    }
}

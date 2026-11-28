import AppKit
import GhosttyTheme
import SwiftUI

struct MarkdownPreview: View {
    let document: MarkdownDocument
    let revision: String
    let resource: PreviewResource
    let assetRefresh: UInt
    var detailsState = MarkdownDetailsState()
    var isCurrent: (@MainActor () -> Bool)? = nil
    var collapsedHeadings: Set<MarkdownDocument.HeadingIdentity> = []
    var onToggleHeading: (MarkdownDocument.HeadingIdentity) -> Void = { _ in }
    var onRevealHeading: (MarkdownDocument.HeadingIdentity) -> Void = { _ in }
    var restoredSourceOffset: Int? = nil
    var synchronizedSourceOffset: Int? = nil
    var restoredViewportY: CGFloat = 0
    var onReadingSourceAnchor: (Int, CGFloat) -> Void = { _, _ in }
    var onReaderSourceScroll: (Int) -> Void = { _ in }
    var onLocateSource: ((Int) -> Void)? = nil
    var openLink: (URL) async -> Bool = { _ in false }
    var navigation: Binding<String?> = .constant(nil)
    var onFindMounted: (MarkdownReaderFind, Bool) -> Void = { _, _ in }
    var canFocus: () -> Bool = { true }
    var onFocused: () -> Void = {}

    @State private var jumpPosition = ScrollPosition(idType: Int.self)
    @State private var linkToOpen: URL?
    @State private var failedLink = false
    @State private var readerIsScrolling = false
    @State private var sourceCoordinates = MarkdownReaderCoordinates()
    @State private var find = MarkdownReaderFind()
    @State private var fallbackText: [NSRange: MarkdownFindFallback] = [:]
    @State private var pendingReveal: (index: Int, sourceOffset: Int?)?
    private let settings = AppSettings.shared
    private var fontScale: CGFloat { CGFloat(settings.readerFontSize / FontSizeRole.reader.defaultSize) }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let rows = renderRows
        let fallbackScope = MarkdownFindFallbackScope(revision: revision, refresh: assetRefresh, dark: colorScheme == .dark)
        let request = find.isPresented && !find.query.isEmpty && isCurrent?() != false
            ? MarkdownReaderFind.Request(revision: revision, query: find.query,
                expanded: detailsState.expanded, collapsed: collapsedHeadings,
                fallbacks: fallbackText.filter { $0.value.isCurrent(in: fallbackScope) }.compactMapValues(\.text))
            : nil
        let result = find.result(for: request)
        let matchCount = result?.count
        let countLabel = find.countLabel(for: matchCount)
        let selectedReading = sourceCoordinates.selection
        let hits = selectedReading == nil ? [] : sourceCoordinates.hits
        let palette = MarkdownReaderColors.theme(dark: colorScheme == .dark)
        let increasedContrast = colorSchemeContrast == .increased
        let findPaint: MarkdownFindRenderer.Paint? = result.flatMap { result in
            guard result.count > 0 else { return nil }
            let style = FindMatchStyle(background: palette.backgroundNSColor, foreground: palette.foregroundNSColor,
                                       increasedContrast: increasedContrast, overText: false)
            return .init(result: result, active: result.matches.range(at: find.current), blocks: document.sourceIndex,
                style: style,
                ordinaryLink: style.linkInk(palette.accentNSColor, active: false, increasedContrast: increasedContrast),
                activeLink: style.linkInk(palette.accentNSColor, active: true, increasedContrast: increasedContrast))
        }
        let selectedFind = selectedReading != nil && findPaint != nil
            ? FindMatchStyle(background: palette.selectionBackgroundNSColor, foreground: palette.selectionForegroundNSColor,
                             increasedContrast: increasedContrast, overText: false) : nil
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let warning = document.warning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(rows, id: \.start) { row in
                            VStack(alignment: .leading, spacing: 0) {
                                if row.end - row.start > 1 {
                                    paragraphRun(row.start..<row.end)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .pointerStyle(.horizontalText)
                                        .modifier(MarkdownGlyphMapping(row: row.start, viewportSize: geometry.size))
                                } else {
                                    MarkdownNativeBlockView(block: document.blocks[row.start].content,
                                                            resource: resource, assetRefresh: assetRefresh,
                                                            anchor: document.blocks[row.start].anchor,
                                                            headingIdentity: headingIdentity(at: row.start),
                                                            collapsed: headingIdentity(at: row.start)
                                                                .map { collapsedHeadings.contains($0) } ?? false,
                                                            onToggleHeading: onToggleHeading)
                                        .modifier(MarkdownGlyphMapping(row: row.start, viewportSize: geometry.size))
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .background {
                        MarkdownReaderClipBridge(
                            coordinates: sourceCoordinates, document: document,
                            detailsState: detailsState,
                            collapsedHeadings: collapsedHeadings,
                            onLocateSource: onLocateSource
                        )
                        .frame(width: 0, height: 0)
                    }
                    .font(.system(size: CGFloat(settings.readerFontSize)))
                    .lineSpacing(4 * fontScale)
                    .foregroundStyle(Color(nsColor: palette.foregroundNSColor))
                    .tint(Color(nsColor: palette.accentNSColor))
                    .frame(maxWidth: 890, alignment: .leading)
                    .padding(geometry.size.width < 768 ? 15 : 45)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .coordinateSpace(name: "bailey.markdown.content")
                    .modifier(MarkdownLinkCursor())
                    .textRenderer(MarkdownFindRenderer(paint: findPaint))
                }
                .scrollPosition($jumpPosition)
                .accessibilityIdentifier("bailey.markdown.preview")
                .coordinateSpace(name: "bailey.markdown.reader")
                .environment(detailsState)
                .environment(\.markdownCanToggleDetails, isCurrent)
                .environment(\.markdownHeadingNames, document.headingNamesByOffset)
                .environment(\.markdownFootnoteFragments, document.footnoteFragments)
                .environment(\.panelFontScale, fontScale)
                .overlay {
                    if let selectedReading {
                        Canvas { context, size in
                            let background = Color(nsColor: palette.selectionBackgroundNSColor)
                            let foreground = Color(nsColor: palette.selectionForegroundNSColor)
                            let viewport = CGRect(origin: .zero, size: size)
                            for hit in hits where hit.viewportFrame.intersects(viewport) {
                                guard let index = document.sourceIndex.block(containing: hit.mark.source),
                                      let source = document.blocks[index].sourceRange,
                                      let selection = selectedReading.range(in: index, source: source) else { continue }
                                hit.drawSelection(blockIndex: index, selection: selection, find: findPaint, style: selectedFind,
                                                  viewport: viewport, in: context, background: background, foreground: foreground)
                            }
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .onPreferenceChange(MarkdownReaderLayoutPreference.self) { layout in
                    let firstRowChanged = readerIsScrolling && sourceCoordinates.visibleRows.min() != layout.visibleRows.min()
                    sourceCoordinates.layout = layout
                    if firstRowChanged {
                        reportReaderScroll()
                    } else if !readerIsScrolling {
                        sourceCoordinates.scrollPending()
                    }
                }
                .onPreferenceChange(MarkdownFindFallbackPreference.self) { reports in
                    var known = fallbackText.filter { $0.value.isCurrent(in: fallbackScope) }
                    for report in reports where report.isCurrent(in: fallbackScope) {
                        known[report.source] = report.text == nil ? nil : report
                    }
                    if known != fallbackText { fallbackText = known }
                }
                .onChange(of: fallbackScope) { _, scope in
                    fallbackText = fallbackText.filter { $0.value.isCurrent(in: scope) }
                }
                .environment(\.markdownFindRevision, revision)
                .onPreferenceChange(MarkdownEmbeddedSourceHitPreference.self) { hits in
                    sourceCoordinates.embeddedHits = hits
                    if !readerIsScrolling { sourceCoordinates.scrollPending() }
                }
                .onScrollPhaseChange { _, phase in
                    let isUserScroll = phase == .interacting || phase == .decelerating
                    if readerIsScrolling && !isUserScroll {
                        reportReaderScroll()
                    }
                    if isUserScroll && !readerIsScrolling {
                        sourceCoordinates.pendingSource = nil
                        sourceCoordinates.lastReportedOffset = nil
                    }
                    readerIsScrolling = isUserScroll
                }
                .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, _ in
                    if readerIsScrolling {
                        reportReaderScroll()
                    } else {
                        sourceCoordinates.scrollPending()
                    }
                }
                .onChange(of: collapsedHeadings) { _, _ in
                    sourceCoordinates.clearSelection()
                    sourceCoordinates.pendingSource = nil
                    guard let pendingReveal,
                          document.collapsedAncestors(
                            of: pendingReveal.index, collapsed: collapsedHeadings
                          ).isEmpty else { return }
                    self.pendingReveal = nil
                    scroll(to: pendingReveal.index, sourceOffset: pendingReveal.sourceOffset,
                           rows: renderRows)
                }
                .onChange(of: revision, initial: true) { _, _ in
                    sourceCoordinates.pendingSource = nil
                    guard !readerIsScrolling, let offset = restoredSourceOffset ?? synchronizedSourceOffset,
                          let block = document.sourceIndex.block(atUTF16Offset: offset) else { return }
                    scroll(to: block, sourceOffset: offset, viewportY: restoredViewportY, rows: rows)
                }
                .onChange(of: fontScale) { _, _ in
                    let anchor = restoredSourceOffset.map { (offset: $0, viewportY: restoredViewportY) }
                        ?? sourceCoordinates.firstVisibleSource()
                    guard !readerIsScrolling, let anchor,
                          let block = document.sourceIndex.block(atUTF16Offset: anchor.offset) else { return }
                    scroll(to: block, sourceOffset: anchor.offset, viewportY: anchor.viewportY, rows: rows)
                }
                .onChange(of: synchronizedSourceOffset) { _, offset in
                    guard !readerIsScrolling, let offset,
                          let block = document.sourceIndex.block(atUTF16Offset: offset) else { return }
                    scroll(to: block, sourceOffset: offset, rows: rows)
                }
                .task(id: navigation.wrappedValue) {
                    guard isCurrent?() != false, let fragment = navigation.wrappedValue else { return }
                    failedLink = !navigate(to: fragment, rows: rows)
                    navigation.wrappedValue = nil
                }
                .environment(\.openURL, OpenURLAction { url in
                    guard isCurrent?() != false else { return .discarded }
                    if url.absoluteString.hasPrefix("#") {
                        let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment
                        failedLink = !(fragment.map { navigate(to: $0, rows: rows) } ?? false)
                    } else {
                        linkToOpen = url
                    }
                    return .handled
                })
                if find.isPresented {
                    @Bindable var find = find
                    FindWidget(query: $find.query,
                        count: countLabel, hasMatches: (matchCount ?? 0) > 0,
                        noResults: matchCount == 0, focusRequest: find.focusRequest,
                        canFocus: { find.isPresented && canFocus() && find.window?.isKeyWindow == true },
                        onFocused: { sourceCoordinates.attachedBridge?.yieldReaderFocus(); onFocused() },
                        navigate: { forward in find.navigate(forward: forward, request: request) },
                        dismiss: { find.dismiss() },
                        restoreFocus: {
                            DispatchQueue.main.async {
                                guard !find.isPresented, canFocus(), NSApp.isActive,
                                      find.window?.isKeyWindow == true else { return }
                                sourceCoordinates.attachedBridge?.focusReader()
                            }
                        },
                        reportFrame: { sourceCoordinates.findFrame = $0 },
                        options: { EmptyView() }, replacement: { _, _ in EmptyView() })
                }
                if failedLink {
                    Label("Could not open this link.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
        }
        .background(Color(nsColor: palette.backgroundNSColor))
        .onAppear {
            find.coordinates = sourceCoordinates
            onFindMounted(find, true)
        }
        .onDisappear {
            find.dismiss()
            find.coordinates = nil
            onFindMounted(find, false)
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard let request, isCurrent?() != false else {
                find.invalidateResults()
                return
            }
            let result = await MarkdownSelectionText.find(request.query, in: document,
                                                          details: request.expanded, collapsed: request.collapsed,
                                                          fallbacks: request.fallbacks)
            guard !Task.isCancelled, isCurrent?() != false else { return }
            find.accept(result, request: request)
        }
        .onChange(of: find.revealRequest) { _, _ in
            guard isCurrent?() != false, let result = find.result(for: request),
                  let target = result.location(at: find.current) else { return }
            let height = sourceCoordinates.scrollView?.contentView.bounds.height ?? 0
            scroll(to: target.blockIndex, sourceOffset: target.sourceOffset,
                   presentation: result.presentation(at: find.current), viewportY: height / 3,
                   findTarget: .init(result: result, index: find.current, blockIndex: target.blockIndex), rows: rows)
        }
        .environment(\.markdownSourceLocation, onLocateSource)
        .onChange(of: revision) { _, _ in
            sourceCoordinates.clearSelection()
            pendingReveal = nil
            linkToOpen = nil
            failedLink = false
        }
        .task(id: linkToOpen) {
            guard let url = linkToOpen else { return }
            let opened = await openLink(url)
            guard !Task.isCancelled else { return }
            failedLink = !opened
            linkToOpen = nil
        }
    }

    private func navigate(to fragment: String, rows: [RenderRow]) -> Bool {
        guard let target = document.anchorTarget(fragment) else { return false }
        for disclosure in target.disclosures where !detailsState.isExpanded(
            disclosure.identity, initiallyOpen: disclosure.initiallyOpen
        ) {
            detailsState.toggle(disclosure.identity, initiallyOpen: disclosure.initiallyOpen)
        }
        revealAndScroll(to: target.blockIndex, sourceOffset: target.source?.location, rows: rows)
        return true
    }

    private func headingIdentity(at index: Int) -> MarkdownDocument.HeadingIdentity? {
        let block = document.blocks[index]
        guard case .heading = block.content, let anchor = block.anchor,
              let offset = block.sourceRange?.location else { return nil }
        return .init(offset: offset, anchor: anchor)
    }

    private func revealAndScroll(to index: Int, sourceOffset: Int? = nil,
                                 rows: [RenderRow]) {
        var hidden = document.collapsedAncestors(of: index, collapsed: collapsedHeadings)
        if let heading = headingIdentity(at: index), collapsedHeadings.contains(heading) {
            hidden.append(heading)
        }
        if hidden.isEmpty {
            scroll(to: index, sourceOffset: sourceOffset, rows: rows)
        } else {
            pendingReveal = (index, sourceOffset)
            for heading in hidden { onRevealHeading(heading) }
        }
    }

    private func reportReaderScroll() {
        if let visible = sourceCoordinates.firstVisibleSource() {
            onReadingSourceAnchor(visible.offset, visible.viewportY)
            if sourceCoordinates.lastReportedOffset != visible.offset {
                sourceCoordinates.lastReportedOffset = visible.offset
                onReaderSourceScroll(visible.offset)
            }
        } else if let block = sourceCoordinates.visibleRows.min(), let offset = blockSourceOffset(block) {
            onReadingSourceAnchor(offset, 0)
            onReaderSourceScroll(offset)
        }
    }

    private func blockSourceOffset(_ block: Int) -> Int? {
        guard document.blocks.indices.contains(block) else { return nil }
        return document.blocks[block].sourceRange?.location
    }

    private func scroll(to block: Int, sourceOffset: Int? = nil,
                        presentation: MarkdownDisplaySpan? = nil, viewportY: CGFloat = 0,
                        findTarget: MarkdownReaderCoordinates.FindTarget? = nil, rows: [RenderRow]) {
        guard let row = rows.first(where: { $0.start <= block && block < $0.end }) else { return }
        if let sourceOffset {
            // Keep the requested anchor through subsequent text and image re-layout.
            // Only a new navigation target or explicit user scrolling supersedes it.
            let visible = sourceCoordinates.visibleRows.contains(row.start)
            sourceCoordinates.pendingSource = (sourceOffset, viewportY, visible ? nil : row.start, presentation,
                                               findTarget != nil, findTarget)
            onReadingSourceAnchor(sourceOffset, viewportY)
            // A lazy stack can retain layout preferences for offscreen rows.
            // Mount the requested row before trusting its glyph coordinates.
            if visible, sourceCoordinates.scrollPending() { return }
        } else {
            sourceCoordinates.pendingSource = nil
            if let offset = blockSourceOffset(block) { onReadingSourceAnchor(offset, 0) }
        }
        jumpPosition.scrollTo(id: row.start, anchor: .top)
    }

    private struct RenderRow {
        let start: Int
        let end: Int
    }

    // One SwiftUI Text owns consecutive prose, so text selection can cross paragraphs.
    // Keep groups bounded: a single giant Text would defeat long-document lazy layout.
    private var renderRows: [RenderRow] {
        let visible = document.visibleBlockIndices(collapsed: collapsedHeadings)
        var result: [RenderRow] = []
        var cursor = 0
        while cursor < visible.count {
            let start = visible[cursor]
            var end = start + 1
            if canMergeParagraph(at: start) {
                while cursor + (end - start) < visible.count, end - start < 12 {
                    guard visible[cursor + end - start] == end,
                          canMergeParagraph(at: end) else { break }
                    end += 1
                }
            }
            result.append(RenderRow(start: start, end: end))
            cursor += end - start
        }
        return result
    }

    private func canMergeParagraph(at index: Int) -> Bool {
        guard case let .paragraph(inline) = document.blocks[index].content else { return false }
        return !MarkdownMixedParagraph.containsEmbedded(inline)
    }

    private func paragraphRun(_ indices: Range<Int>) -> Text {
        var result = Text(verbatim: "")
        for index in indices {
            if index != indices.lowerBound { result = result + Text(verbatim: "\n\n") }
            if case .paragraph(let inline) = document.blocks[index].content {
                result = result + MarkdownNativeText.make(inline, fontScale: fontScale,
                                                         fragments: document.footnoteFragments)
            }
        }
        return result
    }
}

/// Reader-owned search. The window only presents this mounted surface.
@MainActor
@Observable
final class MarkdownReaderFind {
    struct Request: Hashable {
        let revision: String
        let query: String
        let expanded: [MarkdownHTML.DetailIdentity: Bool]
        let collapsed: Set<MarkdownDocument.HeadingIdentity>
        var fallbacks: [NSRange: String] = [:]
    }

    fileprivate weak var coordinates: MarkdownReaderCoordinates?
    var window: NSWindow? { coordinates?.attachedBridge?.window }
    private(set) var isPresented = false
    var query = "" { didSet { if query != oldValue { invalidateResults() } } }
    private(set) var focusRequest = 0
    private(set) var revealRequest = 0
    private(set) var current = 0
    private var accepted: (Request, MarkdownSelectionText.FindResults)?

    func present() {
        guard let bridge = coordinates?.attachedBridge, let window = bridge.window else { return }
        if window.firstResponder === bridge {
            if let coordinates, let selection = coordinates.selection, let document = coordinates.document,
               let value = MarkdownSelectionText.querySeed(selection, from: document,
                   details: bridge.detailsState?.expanded ?? [:], collapsed: bridge.collapsedHeadings) {
                query = value
            }
        }
        isPresented = true
        focusRequest &+= 1
    }

    func dismiss() {
        isPresented = false
        invalidateResults()
        coordinates?.findFrame = .zero
    }

    func invalidateResults() {
        if accepted != nil { accepted = nil }
        if current != 0 { current = 0 }
        if coordinates?.pendingSource?.fromFind == true { coordinates?.pendingSource = nil }
    }

    func result(for request: Request?) -> MarkdownSelectionText.FindResults? {
        guard let request, isPresented, query == request.query, accepted?.0 == request else { return nil }
        return accepted?.1
    }

    func countLabel(for total: Int?) -> String {
        guard let total else { return "" }
        return total == 0 ? String(localized: "No matches", table: "Interface")
            : String(localized: "\(String(current + 1)) of \(total)", table: "Editor")
    }

    func accept(_ result: MarkdownSelectionText.FindResults?, request: Request) {
        guard isPresented, query == request.query else { return }
        let previous = accepted
        let oldIndex = current
        accepted = result.map { (request, $0) }
        guard let result, result.count > 0 else { current = 0; return }
        if let previous, previous.0.query == request.query, previous.0.revision == request.revision,
           let position = previous.1.location(at: oldIndex),
           let index = result.index(containing: position, presentation: previous.1.presentation(at: oldIndex)) {
            current = index
            return
        }
        current = min(oldIndex, result.count - 1)
        revealRequest &+= 1
    }

    func navigate(forward: Bool, request: Request?) {
        guard let count = result(for: request)?.count, count > 0 else { return }
        current = (current + (forward ? 1 : count - 1)) % count
        revealRequest &+= 1
    }
}

@MainActor
@Observable
private final class MarkdownReaderCoordinates {
    @ObservationIgnored weak var scrollView: NSScrollView?
    // The command menu observes the actual native reader attachment, not a SwiftUI onAppear approximation.
    weak var attachedBridge: MarkdownReaderClipView?
    var layout = MarkdownReaderLayout()
    var hits: [MarkdownGlyphHit] { layout.hits }
    @ObservationIgnored var embeddedHits: [MarkdownEmbeddedSourceHit] = []
    @ObservationIgnored var lastReportedOffset: Int?
    struct FindTarget {
        let result: MarkdownSelectionText.FindResults
        let index: Int
        let blockIndex: Int
    }
    @ObservationIgnored var pendingSource: (offset: Int, viewportY: CGFloat, waitingForRow: Int?, presentation: MarkdownDisplaySpan?, fromFind: Bool, horizontalTarget: FindTarget?)?
    var visibleRows: Set<Int> { layout.visibleRows }
    @ObservationIgnored var document: MarkdownDocument?
    private(set) var selection: MarkdownReadingSelection?
    @ObservationIgnored var findFrame = CGRect.zero

    func clearSelection() {
        guard selection != nil else { return }
        selection = nil
    }

    private func position(for range: NSRange, trailing: Bool) -> MarkdownReadingPosition? {
        guard let index = document?.sourceIndex.block(containing: range) else { return nil }
        return .init(blockIndex: index, sourceOffset: trailing ? NSMaxRange(range) : range.location)
    }

    func insertionPosition(for glyph: MarkdownSelectionGlyph, at point: CGPoint) -> MarkdownReadingPosition? {
        position(for: glyph.source, trailing: point.x >= glyph.frame.midX)
    }

    func insertionPosition(at point: CGPoint) -> MarkdownReadingPosition? {
        nearestGlyph(to: point).flatMap { insertionPosition(for: $0, at: point) }
    }

    func select(from start: MarkdownSelectionGlyph, to end: MarkdownSelectionGlyph) {
        guard let startLeading = position(for: start.source, trailing: false),
              let startTrailing = position(for: start.source, trailing: true),
              let endLeading = position(for: end.source, trailing: false),
              let endTrailing = position(for: end.source, trailing: true) else { return }
        select(between: min(startLeading, endLeading), and: max(startTrailing, endTrailing))
    }

    func select(between anchor: MarkdownReadingPosition, and caret: MarkdownReadingPosition) {
        guard anchor != caret else { clearSelection(); return }
        let updated = MarkdownReadingSelection(between: anchor, and: caret)
        guard updated != selection else { return }
        selection = updated
    }

    func nextBoundary(from caret: MarkdownReadingPosition, forward: Bool) -> MarkdownReadingPosition? {
        var candidate: MarkdownReadingPosition?
        for hit in hits {
            for glyph in hit.selectionGlyphs() {
                guard let boundary = position(for: glyph.source, trailing: forward),
                      forward ? boundary > caret : boundary < caret else { continue }
                if let best = candidate {
                    candidate = forward ? min(best, boundary) : max(best, boundary)
                } else {
                    candidate = boundary
                }
            }
        }
        return candidate
    }

    func sourceOffset(atViewportPoint point: CGPoint) -> Int? {
        for hit in hits {
            if let source = hit.sourceOffset(atViewportPoint: point) { return source }
        }
        return nil
    }

    func nearestGlyph(to point: CGPoint) -> MarkdownSelectionGlyph? {
        var nearest: MarkdownGlyphHit?
        var nearestDistance = CGFloat.infinity
        for hit in hits {
            let rect = hit.viewportFrame
            guard !rect.isNull, !rect.isEmpty else { continue }
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let distance = dy * dy * 4 + dx * dx
            if distance < nearestDistance {
                nearest = hit
                nearestDistance = distance
            }
        }
        guard let hit = nearest else { return nil }
        var closest: MarkdownSelectionGlyph?
        var closestDistance = CGFloat.infinity
        for glyph in hit.selectionGlyphs(visibleOnly: true) {
            let rect = glyph.frame
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let distance = dy * dy * 4 + dx * dx
            if distance < closestDistance {
                closest = glyph
                closestDistance = distance
            }
        }
        return closest
    }

    func copySelection(details: [MarkdownHTML.DetailIdentity: Bool],
                       collapsed: Set<MarkdownDocument.HeadingIdentity>) -> String? {
        guard let selection, let document else { return nil }
        return MarkdownSelectionText.copy(
            selection, from: document, details: details, collapsed: collapsed
        )
    }

    @discardableResult
    func scrollPending() -> Bool {
        guard var pendingSource else { return false }
        if let row = pendingSource.waitingForRow, !visibleRows.contains(row) { return false }
        guard scroll(to: pendingSource.offset, atViewportY: pendingSource.viewportY,
                     presentation: pendingSource.presentation, horizontalTarget: pendingSource.horizontalTarget) else { return false }
        pendingSource.waitingForRow = nil
        // Horizontal navigation belongs to the explicit Find request, not subsequent
        // layout restores. Do not undo a reader's manual horizontal scrolling.
        pendingSource.horizontalTarget = nil
        self.pendingSource = pendingSource
        return true
    }

    func firstVisibleSource() -> (offset: Int, viewportY: CGFloat)? {
        guard let height = scrollView?.contentView.bounds.height else { return nil }
        var first: (offset: Int, frame: CGRect)?
        func consider(_ frame: CGRect, offset: Int) {
            guard frame.maxY > 0, frame.minY < height else { return }
            if let current = first {
                guard frame.minY < current.frame.minY - 1
                    || abs(frame.minY - current.frame.minY) <= 1 && frame.minX < current.frame.minX
                else { return }
            }
            first = (offset, frame)
        }
        for hit in hits {
            consider(hit.viewportFrame, offset: hit.firstSourceOffset)
        }
        for hit in embeddedHits {
            consider(hit.viewportFrame, offset: hit.source.location)
        }
        return first.map { ($0.offset, $0.frame.minY) }
    }

    private func scroll(to offset: Int, atViewportY viewportY: CGFloat, presentation: MarkdownDisplaySpan?,
                        horizontalTarget: FindTarget?) -> Bool {
        for hit in hits where NSLocationInRange(offset, hit.mark.source) {
            let frame = presentation.map { hit.viewportFrame(forPresentation: $0) }
                ?? hit.viewportFrame(forSourceOffset: offset)
            if let frame {
                if let target = horizontalTarget, !hit.horizontalScopes.isEmpty {
                    var extent = frame
                    if let active = target.result.matches.range(at: target.index) {
                        let sources = target.result.sourceRanges(at: target.index)
                        for candidate in hits where candidate.horizontalScopes == hit.horizontalScopes {
                            guard candidate.layoutFrame.minY < frame.maxY,
                                  candidate.layoutFrame.maxY > frame.minY,
                                  sources.contains(where: { NSIntersectionRange($0, candidate.mark.source).length > 0 }) else { continue }
                            if let matched = candidate.activeFindFrame(target.result, blockIndex: target.blockIndex, active: active) {
                                extent = extent.union(matched)
                            }
                        }
                    }
                    if !hit.revealHorizontally(extent, firstGlyph: frame, in: scrollView) { return false }
                }
                return align(hit.documentFrame(for: frame), atViewportY: viewportY)
            }
        }
        guard presentation == nil else { return false }
        for hit in embeddedHits where NSLocationInRange(offset, hit.source) {
            return align(hit.documentFrame, atViewportY: viewportY)
        }
        return false
    }

    private func align(_ frame: CGRect, atViewportY viewportY: CGFloat) -> Bool {
        guard let scrollView, let document = scrollView.documentView,
              frame.width > 0, frame.height > 0 else { return false }
        let clip = scrollView.contentView
        let maximumY = max(0, document.frame.height - clip.bounds.height)
        let target = min(max(0, frame.minY - viewportY), maximumY)
        if abs(clip.bounds.minY - target) > 1 {
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
            scrollView.reflectScrolledClipView(clip)
        }
        return true
    }
}

/// Reuses the reader ScrollView and Text.Layout for cross-structure selection and source navigation.
private struct MarkdownReaderClipBridge: NSViewRepresentable {
    let coordinates: MarkdownReaderCoordinates
    let document: MarkdownDocument
    let detailsState: MarkdownDetailsState
    let collapsedHeadings: Set<MarkdownDocument.HeadingIdentity>
    let onLocateSource: ((Int) -> Void)?

    func makeNSView(context: Context) -> MarkdownReaderClipView {
        MarkdownReaderClipView()
    }

    func updateNSView(_ view: MarkdownReaderClipView, context: Context) {
        view.coordinates = coordinates
        view.detailsState = detailsState
        view.collapsedHeadings = collapsedHeadings
        view.onLocateSource = onLocateSource
        coordinates.document = document
        view.attach()
    }

    static func dismantleNSView(_ view: MarkdownReaderClipView, coordinator: ()) {
        view.detachSelectionGesture()
        view.detachKeyboardMonitor()
        view.onLocateSource = nil
        view.detailsState = nil
        if let coordinates = view.coordinates, coordinates.attachedBridge === view {
            coordinates.attachedBridge = nil
            coordinates.scrollView = nil
            coordinates.document = nil
        }
        view.coordinates = nil
    }
}

private final class MarkdownReaderClipView: NSView, NSGestureRecognizerDelegate {
    var coordinates: MarkdownReaderCoordinates?
    var detailsState: MarkdownDetailsState?
    var collapsedHeadings: Set<MarkdownDocument.HeadingIdentity> = []
    var onLocateSource: ((Int) -> Void)?
    private var dragAnchor: MarkdownSelectionGlyph?
    private var selectionAnchor: MarkdownReadingPosition?
    private var selectionCaret: MarkdownReadingPosition?
    private var keyboardMonitor: Any?
    private weak var observedClipView: NSClipView?
    private var hasScheduledAnchorRestore = false
    private var previewHasInputFocus = false
    private lazy var selectionGesture = NSPanGestureRecognizer(target: self, action: #selector(selectText(_:)))
    private lazy var sourceClickGesture: NSClickGestureRecognizer = {
        let recognizer = NSClickGestureRecognizer(target: self, action: #selector(locateSource(_:)))
        recognizer.numberOfClicksRequired = 2
        recognizer.delegate = self
        return recognizer
    }()

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        true
    }

    private func viewportPoint(_ point: NSPoint, in clip: NSClipView) -> CGPoint {
        let bounds = clip.bounds
        return CGPoint(x: point.x - bounds.minX,
                       y: clip.isFlipped ? point.y - bounds.minY : bounds.maxY - point.y)
    }

    @objc private func locateSource(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended,
              let clip = coordinates?.scrollView?.contentView else { return }
        let point = viewportPoint(recognizer.location(in: clip), in: clip)
        guard let offset = coordinates?.sourceOffset(atViewportPoint: point) else { return }
        onLocateSource?(offset)
    }

    @objc private func selectText(_ recognizer: NSPanGestureRecognizer) {
        guard let coordinates, let clip = coordinates.scrollView?.contentView else { return }
        let location = recognizer.location(in: clip)
        let delta = recognizer.translation(in: clip)
        let point = viewportPoint(location, in: clip)
        let origin = viewportPoint(CGPoint(x: location.x - delta.x, y: location.y - delta.y), in: clip)
        switch recognizer.state {
        case .began:
            dragAnchor = coordinates.nearestGlyph(to: origin)
            selectionAnchor = dragAnchor.flatMap { coordinates.insertionPosition(for: $0, at: origin) }
            selectionCaret = selectionAnchor
            coordinates.clearSelection()
        case .changed, .ended:
            if dragAnchor == nil { dragAnchor = coordinates.nearestGlyph(to: origin) }
            guard let anchor = dragAnchor,
                  let end = coordinates.nearestGlyph(to: point) else { return }
            coordinates.select(from: anchor, to: end)
            selectionCaret = coordinates.insertionPosition(for: end, at: point)
            if recognizer.state == .ended {
                window?.makeFirstResponder(self)
                dragAnchor = nil
            }
        default:
            dragAnchor = nil
        }
    }

    @objc func copy(_ sender: Any?) {
        guard let text = coordinates?.copySelection(
            details: detailsState?.expanded ?? [:], collapsed: collapsedHeadings
        ), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard let document = coordinates?.document,
              let selection = MarkdownSelectionText.fullSelection(
                in: document, collapsed: collapsedHeadings
              ) else { return }
        selectionAnchor = selection.lower
        selectionCaret = selection.upper
        coordinates?.select(between: selection.lower, and: selection.upper)
    }

    override func cancelOperation(_ sender: Any?) {
        coordinates?.clearSelection()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attach()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, coordinates?.attachedBridge === self {
            detachSelectionGesture()
            detachKeyboardMonitor()
            coordinates?.attachedBridge = nil
            coordinates?.scrollView = nil
        } else {
            attach()
        }
    }

    func attach() {
        guard window != nil, let coordinates, let scrollView = enclosingScrollView,
              coordinates.attachedBridge !== self || coordinates.scrollView !== scrollView else { return }
        detachSelectionGesture()
        coordinates.attachedBridge = self
        coordinates.scrollView = scrollView
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: clip
        )
        observedClipView = clip
        selectionGesture.delegate = self
        clip.addGestureRecognizer(selectionGesture)
        scrollView.contentView.addGestureRecognizer(sourceClickGesture)
        if keyboardMonitor == nil {
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .keyDown]
            ) { [weak self] event in
                guard let self else { return event }
                return self.routeReaderSelection(event)
            }
        }
        coordinates.scrollPending()
    }

    @objc private func clipBoundsChanged(_ notification: Notification) {
        guard coordinates?.pendingSource != nil, !hasScheduledAnchorRestore else { return }
        hasScheduledAnchorRestore = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasScheduledAnchorRestore = false
            guard self.window != nil, let coordinates = self.coordinates,
                  coordinates.scrollView?.contentView === self.observedClipView else { return }
            coordinates.scrollPending()
        }
    }

    private func routeReaderSelection(_ event: NSEvent) -> NSEvent? {
        guard let window, let scrollView = coordinates?.scrollView else { return event }
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            let clip = scrollView.contentView
            let location = clip.convert(event.locationInWindow, from: nil)
            let point = viewportPoint(location, in: clip)
            if event.window === window, coordinates?.findFrame.contains(point) == true {
                yieldReaderFocus()
                return event
            }
            previewHasInputFocus = event.window === window && clip.bounds.contains(location)
            if previewHasInputFocus, event.type == .leftMouseDown {
                if event.modifierFlags.contains(.shift), let anchor = selectionAnchor,
                   let caret = coordinates?.insertionPosition(at: point) {
                    selectionCaret = caret
                    coordinates?.select(between: anchor, and: caret)
                    window.makeFirstResponder(self)
                    return nil
                }
                selectionAnchor = coordinates?.insertionPosition(at: point)
                selectionCaret = selectionAnchor
            } else {
                selectionAnchor = nil
                selectionCaret = nil
            }
            coordinates?.clearSelection()
            return event
        }
        guard previewHasInputFocus, event.window === window, window.isKeyWindow,
              !(window.firstResponder is NSTextView) else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
            selectAll(nil)
            window.makeFirstResponder(self)
            return nil
        }
        if modifiers == .shift, let caret = selectionCaret,
           let anchor = selectionAnchor, event.keyCode == 123 || event.keyCode == 124,
           let next = coordinates?.nextBoundary(from: caret, forward: event.keyCode == 124) {
            selectionCaret = next
            coordinates?.select(between: anchor, and: next)
            window.makeFirstResponder(self)
            return nil
        }
        return event
    }

    func yieldReaderFocus() { previewHasInputFocus = false }

    func focusReader() {
        previewHasInputFocus = window?.makeFirstResponder(self) == true
    }

    func detachKeyboardMonitor() {
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        keyboardMonitor = nil
        previewHasInputFocus = false
        selectionAnchor = nil
        selectionCaret = nil
    }

    func detachSelectionGesture() {
        if let observedClipView {
            NotificationCenter.default.removeObserver(
                self, name: NSView.boundsDidChangeNotification, object: observedClipView
            )
        }
        observedClipView = nil
        selectionGesture.view?.removeGestureRecognizer(selectionGesture)
        sourceClickGesture.view?.removeGestureRecognizer(sourceClickGesture)
    }
}

private struct MarkdownFindFallbackScope: Equatable {
    let revision: String
    let refresh: UInt
    let dark: Bool
}

struct MarkdownFindFallback: Hashable, Sendable {
    let revision: String
    let source: NSRange
    let text: String?
    let refresh: UInt?
    let dark: Bool?

    fileprivate func isCurrent(in scope: MarkdownFindFallbackScope) -> Bool {
        revision == scope.revision && (refresh == nil || refresh == scope.refresh)
            && (dark == nil || dark == scope.dark)
    }
}

struct MarkdownFindFallbackPreference: PreferenceKey {
    static var defaultValue: [MarkdownFindFallback] { [] }
    static func reduce(value: inout [MarkdownFindFallback], nextValue: () -> [MarkdownFindFallback]) {
        value.append(contentsOf: nextValue())
    }
}

private struct MarkdownFindRevisionKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    var markdownFindRevision: String {
        get { self[MarkdownFindRevisionKey.self] }
        set { self[MarkdownFindRevisionKey.self] = newValue }
    }
}

/// Reports actual resource outcomes. An absent report means an unmounted view,
/// not a successful resource. Only known failures are retained by the reader.
struct MarkdownFindFallbackReport: ViewModifier {
    let source: NSRange?
    let text: String?
    var resolved = true
    var refresh: UInt? = nil
    var dark: Bool? = nil
    @Environment(\.markdownFindRevision) private var revision

    func body(content: Content) -> some View {
        content.preference(key: MarkdownFindFallbackPreference.self,
            value: resolved ? source.map {
                [.init(revision: revision, source: $0, text: text, refresh: refresh, dark: dark)]
            } ?? [] : [])
    }
}

struct MarkdownFindFallbackText: View {
    let text: String
    let source: NSRange?

    var body: some View {
        MarkdownNativeText.make([.text(text, source: source)])
    }
}

nonisolated struct MarkdownSourceGlyph: TextAttribute, Equatable {
    let source: NSRange
    let displayLength: Int
    var sourceRuns: [MarkdownSourceRun] = []
    var displayedLineStarts: [Int] = []

    func transformedSpan(for display: NSRange) -> MarkdownDisplaySpan? {
        if sourceRuns.isEmpty {
            guard source.length != displayLength else { return nil }
            return .init(source: source, range: display, length: displayLength)
        }
        var lower = 0, upper = sourceRuns.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if NSMaxRange(sourceRuns[mid].displayed) <= display.location { lower = mid + 1 }
            else { upper = mid }
        }
        guard lower < sourceRuns.count else { return nil }
        let run = sourceRuns[lower]
        guard run.displayed.length != run.original.length,
              NSLocationInRange(display.location, run.displayed) else { return nil }
        return .init(source: run.original,
                     range: NSRange(location: display.location - run.displayed.location,
                                    length: min(display.length, NSMaxRange(run.displayed) - display.location)),
                     length: run.displayed.length)
    }

    func original(for display: NSRange) -> NSRange? {
        if sourceRuns.isEmpty {
            guard source.length == displayLength else { return source }
            return NSRange(location: source.location + display.location, length: display.length)
        }
        var lower = 0
        var upper = sourceRuns.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if NSMaxRange(sourceRuns[mid].displayed) <= display.location { lower = mid + 1 }
            else { upper = mid }
        }
        guard lower < sourceRuns.count else { return nil }
        let run = sourceRuns[lower]
        guard run.displayed.location <= display.location,
              display.location < NSMaxRange(run.displayed) else { return nil }
        if run.displayed.length != run.original.length { return run.original }
        let offset = display.location - run.displayed.location
        return NSRange(location: run.original.location + offset,
                       length: min(display.length, run.original.length - offset))
    }
}

private struct MarkdownSelectionGlyph {
    let source: NSRange
    let frame: CGRect
}

private struct MarkdownGlyphHit: Equatable {
    let mark: MarkdownSourceGlyph
    let first: Text.Layout.CharacterIndex
    let run: Text.Layout.Run
    let viewportOrigin: CGPoint
    let documentOrigin: CGPoint
    let isLink: Bool
    let displayedLineStart: Int
    let horizontalScopes: [MarkdownHorizontalScope]

    private func clipped(_ frame: CGRect) -> CGRect {
        horizontalScopes.reduce(frame) { $0.intersection($1.frame) }
    }

    var layoutFrame: CGRect {
        run.typographicBounds.rect.offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y)
    }

    var viewportFrame: CGRect { clipped(layoutFrame) }

    func selectionGlyphs(visibleOnly: Bool = false) -> [MarkdownSelectionGlyph] {
        run.compactMap { glyph in
            guard let mapped = source(for: glyph), mapped.length > 0 else { return nil }
            let frame = glyph.typographicBounds.rect.offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y)
            if visibleOnly {
                let visible = clipped(frame)
                guard !visible.isNull, !visible.isEmpty else { return nil }
            }
            return MarkdownSelectionGlyph(source: mapped, frame: frame)
        }
    }

    func revealHorizontally(_ frame: CGRect, firstGlyph: CGRect, in reader: NSScrollView?) -> Bool {
        guard !horizontalScopes.isEmpty else { return true }
        guard let reader else { return false }
        // Resolve every scope before moving any clip; a stale/unmounted scope must
        // not partially scroll an unrelated native container.
        let scrolls = horizontalScopes.compactMap { scope -> NSScrollView? in
            guard !scope.frame.isNull, !scope.frame.isEmpty,
                  let scroll = scope.anchor.enclosingScrollView, scroll !== reader,
                  scroll.window === reader.window, scroll.isDescendant(of: reader),
                  scroll.documentView != nil else { return nil }
            return scroll
        }
        guard scrolls.count == horizontalScopes.count else { return false }
        var target = frame
        var focus = firstGlyph
        for (scope, scroll) in zip(horizontalScopes, scrolls).reversed() {
            let clip = scroll.contentView
            guard let content = scroll.documentView else { return false }
            // A complete match that fits must be visible. For an overlong match,
            // reveal its first reading glyph and as much following text as fits.
            let dx = target.width > scope.frame.width ? focus.minX - scope.frame.minX
                : target.minX < scope.frame.minX ? target.minX - scope.frame.minX
                : max(0, target.maxX - scope.frame.maxX)
            let previous = clip.bounds.minX
            let x = min(max(0, previous + dx), max(0, content.frame.width - clip.bounds.width))
            if abs(x - previous) > 0.5 {
                clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
                scroll.reflectScrolledClipView(clip)
                let displacement = previous - clip.bounds.minX
                target = target.offsetBy(dx: displacement, dy: 0)
                focus = focus.offsetBy(dx: displacement, dy: 0)
            }
            target = target.intersection(scope.frame)
            if target.isNull || target.isEmpty { return false }
        }
        return true
    }

    private func display(for glyph: Text.Layout.RunSlice) -> NSRange? {
        markdownDisplayRange(glyph, first: first, lineStart: displayedLineStart)
    }

    private func source(for glyph: Text.Layout.RunSlice) -> NSRange? {
        display(for: glyph).flatMap { mark.original(for: $0) }
    }

    private func findHighlight(for glyph: Text.Layout.RunSlice, result: MarkdownSelectionText.FindResults,
                               blockIndex: Int, active: NSRange?) -> Bool? {
        guard let display = display(for: glyph), let mapped = mark.original(for: display) else { return nil }
        return result.highlight(blockIndex: blockIndex, source: mapped,
                                presentation: mark.transformedSpan(for: display), active: active)
    }

    func activeFindFrame(_ result: MarkdownSelectionText.FindResults, blockIndex: Int, active: NSRange) -> CGRect? {
        var extent = CGRect.null
        for glyph in run where findHighlight(for: glyph, result: result, blockIndex: blockIndex, active: active) == true {
            extent = extent.union(glyph.typographicBounds.rect)
        }
        return extent.isNull ? nil : extent.offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y)
    }

    func drawSelection(blockIndex: Int, selection: NSRange, find: MarkdownFindRenderer.Paint?, style: FindMatchStyle?,
                       viewport: CGRect, in context: GraphicsContext, background: Color, foreground: Color) {
        guard NSIntersectionRange(mark.source, selection).length > 0 else { return }
        let visible = clipped(viewport)
        guard !visible.isNull, !visible.isEmpty else { return }
        let ordinary = CGMutablePath()
        let current = CGMutablePath()
        var selectedPath = Path()
        var selectedGlyphs: [Text.Layout.RunSlice] = []
        for glyph in run {
            let frame = glyph.typographicBounds.rect
            guard frame.offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y).intersects(visible),
                  let display = display(for: glyph), let mapped = mark.original(for: display),
                  NSIntersectionRange(mapped, selection).length > 0 else { continue }
            selectedGlyphs.append(glyph)
            selectedPath.addRect(frame)
            if let find, let isActive = find.result.highlight(blockIndex: blockIndex, source: mapped,
                presentation: mark.transformedSpan(for: display), active: find.active) {
                (isActive ? current : ordinary).addRect(frame)
            }
        }
        guard !selectedGlyphs.isEmpty else { return }
        var local = context
        local.clip(to: Path(visible))
        local.translateBy(x: viewportOrigin.x, y: viewportOrigin.y)
        local.fill(selectedPath, with: .color(background))
        style?.draw(ordinary: ordinary, current: current, in: local)
        local.clipToLayer { mask in
            for glyph in selectedGlyphs { mask.draw(glyph) }
        }
        local.fill(selectedPath, with: .color(foreground))
    }

    var firstSourceOffset: Int {
        let index = run.characterIndices.min() ?? first
        let distance = first.distance(to: index)
        return mark.original(for: NSRange(
            location: displayedLineStart + max(0, distance), length: 1
        ))?.location
            ?? mark.source.location
    }

    func viewportFrame(forSourceOffset target: Int) -> CGRect? {
        guard target >= mark.source.location, target < NSMaxRange(mark.source) else { return nil }
        for glyph in run {
            guard let mapped = source(for: glyph) else { continue }
            if target >= mapped.location && target < NSMaxRange(mapped) {
                return glyph.typographicBounds.rect
                    .offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y)
            }
        }
        return nil
    }

    func viewportFrame(forPresentation target: MarkdownDisplaySpan) -> CGRect? {
        for glyph in run {
            guard let display = display(for: glyph), let span = mark.transformedSpan(for: display),
                  span.source == target.source, span.length == target.length,
                  NSIntersectionRange(span.range, target.range).length > 0 else { continue }
            return glyph.typographicBounds.rect.offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y)
        }
        return nil
    }

    func documentFrame(for frame: CGRect) -> CGRect {
        frame.offsetBy(dx: documentOrigin.x - viewportOrigin.x, dy: documentOrigin.y - viewportOrigin.y)
    }

    func sourceOffset(atViewportPoint point: CGPoint) -> Int? {
        guard !isLink, viewportFrame.contains(point) else { return nil }
        for glyph in run {
            let frame = glyph.typographicBounds.rect
                .offsetBy(dx: viewportOrigin.x, dy: viewportOrigin.y)
            guard frame.contains(point), let index = glyph.characterIndices.min() else { continue }
            let relative = displayedLineStart + first.distance(to: index)
            guard relative >= 0, relative < mark.displayLength else { return nil }
            return mark.original(for: NSRange(location: relative, length: 1))?.location
        }
        return nil
    }
}

private struct MarkdownReaderLayout: Equatable {
    var visibleRows: Set<Int> = []
    var hits: [MarkdownGlyphHit] = []
}

private struct MarkdownReaderLayoutPreference: PreferenceKey {
    static var defaultValue: MarkdownReaderLayout { .init() }

    static func reduce(value: inout MarkdownReaderLayout, nextValue: () -> MarkdownReaderLayout) {
        let next = nextValue()
        value.visibleRows.formUnion(next.visibleRows)
        value.hits.append(contentsOf: next.hits)
    }
}

private struct MarkdownHorizontalScope: Equatable {
    let anchor: NSView
    let frame: CGRect
}

private struct MarkdownHorizontalScopesKey: EnvironmentKey {
    static let defaultValue: [MarkdownHorizontalScope] = []
}

private extension EnvironmentValues {
    var markdownHorizontalScopes: [MarkdownHorizontalScope] {
        get { self[MarkdownHorizontalScopesKey.self] }
        set { self[MarkdownHorizontalScopesKey.self] = newValue }
    }
}

/// The same layout that paints a horizontally clipped text block identifies its
/// actual native scroll container for selection and explicit Find navigation.
struct MarkdownHorizontalScroll<Content: View>: View {
    @Environment(\.markdownHorizontalScopes) private var parents
    @State private var anchor = NSView()
    @State private var frame = CGRect.null
    @ViewBuilder let content: () -> Content

    var body: some View {
        let scopes = parents + [MarkdownHorizontalScope(anchor: anchor, frame: frame)]
        ScrollView(.horizontal) {
            content()
                .background { MarkdownHorizontalAnchor(view: anchor).frame(width: 0, height: 0) }
                .modifier(MarkdownLinkCursor())
                .modifier(MarkdownGlyphMapping(row: nil, viewportSize: .zero, horizontalScopes: scopes))
                .transformPreference(Text.LayoutKey.self) { $0.removeAll() }
                .environment(\.markdownHorizontalScopes, scopes)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("bailey.markdown.reader")) } action: { frame = $0 }
    }
}

private struct MarkdownHorizontalAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}

private nonisolated func markdownDisplayRange(_ glyph: Text.Layout.RunSlice, first: Text.Layout.CharacterIndex,
                                              lineStart: Int) -> NSRange? {
    guard let start = glyph.characterIndices.min(), let end = glyph.characterIndices.max() else { return nil }
    return NSRange(location: lineStart + max(0, first.distance(to: start)),
                   length: max(1, start.distance(to: end) + 1))
}

/// Both coordinate mapping and native decoration use the same character origins,
/// including styled runs in a single paragraph and absolute offsets in code rows.
private nonisolated func markdownGlyphRuns(in layout: Text.Layout,
    _ visit: (Text.Layout.Run, MarkdownSourceGlyph, Text.Layout.CharacterIndex, Int) -> Void) {
    var firstIndices: [NSRange: Text.Layout.CharacterIndex] = [:]
    let lines = layout.map { line in
        line.compactMap { run -> (Text.Layout.Run, MarkdownSourceGlyph, Text.Layout.CharacterIndex)? in
            guard let mark = run[MarkdownSourceGlyph.self], let first = run.characterIndices.min() else { return nil }
            if mark.displayedLineStarts.isEmpty {
                firstIndices[mark.source] = min(first, firstIndices[mark.source] ?? first)
            }
            return (run, mark, first)
        }
    }
    for (lineIndex, runs) in lines.enumerated() {
        var lineFirst: [NSRange: Text.Layout.CharacterIndex] = [:]
        for (_, mark, first) in runs where !mark.displayedLineStarts.isEmpty {
            lineFirst[mark.source] = min(first, lineFirst[mark.source] ?? first)
        }
        for (run, mark, _) in runs {
            let isCode = !mark.displayedLineStarts.isEmpty
            guard !isCode || mark.displayedLineStarts.indices.contains(lineIndex),
                  let first = isCode ? lineFirst[mark.source] : firstIndices[mark.source] else { continue }
            visit(run, mark, first, isCode ? mark.displayedLineStarts[lineIndex] : 0)
        }
    }
}

/// Find fills are painted before SwiftUI draws the original text once, so
/// link ink, inline annotations and accessibility remain the native text.
private nonisolated struct MarkdownFindRenderer: TextRenderer {
    struct Paint {
        let result: MarkdownSelectionText.FindResults
        let active: NSRange?
        let blocks: MarkdownBlockIndex
        let style: FindMatchStyle
        let ordinaryLink: Color?
        let activeLink: Color?
    }

    let paint: Paint?

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard let paint else {
            for line in layout { context.draw(line) }
            return
        }
        let clip = context.clipBoundingRect
        let ordinary = CGMutablePath(), current = CGMutablePath()
        var linkMatches: [Text.Layout.CharacterIndex: Bool] = [:]
        markdownGlyphRuns(in: layout) { run, mark, first, lineStart in
            guard run.typographicBounds.rect.intersects(clip),
                  let block = paint.blocks.block(containing: mark.source) else { return }
            let isLink = run[MarkdownLinkGlyph.self] != nil
            for glyph in run {
                let frame = glyph.typographicBounds.rect
                guard frame.intersects(clip),
                      let rendered = markdownDisplayRange(glyph, first: first, lineStart: lineStart),
                      let original = mark.original(for: rendered),
                      let active = paint.result.highlight(blockIndex: block, source: original,
                          presentation: mark.transformedSpan(for: rendered), active: paint.active) else { continue }
                (active ? current : ordinary).addRect(frame)
                if isLink, (active ? paint.activeLink : paint.ordinaryLink) != nil,
                   let index = glyph.characterIndices.min() {
                    linkMatches[index] = active
                }
            }
        }
        paint.style.draw(ordinary: ordinary, current: current, in: context)
        guard !linkMatches.isEmpty else {
            for line in layout { context.draw(line) }
            return
        }
        var otherInk = context
        var activeInk = context
        if let color = paint.ordinaryLink { otherInk.addFilter(.alphaMultiply(color)) }
        if let color = paint.activeLink { activeInk.addFilter(.alphaMultiply(color)) }
        for line in layout {
            for run in line {
                guard run[MarkdownLinkGlyph.self] != nil, run.characterIndices.contains(where: { linkMatches[$0] != nil }),
                      !run.isEmpty else {
                    context.draw(run)
                    continue
                }
                var start = run.startIndex
                var active = run[start].characterIndices.min().flatMap { linkMatches[$0] }
                for end in (start + 1)...run.endIndex {
                    let next = end < run.endIndex ? run[end].characterIndices.min().flatMap { linkMatches[$0] } : nil
                    if next != active || end == run.endIndex {
                        let target = active.map { $0 ? activeInk : otherInk } ?? context
                        target.draw(run[start..<end])
                        start = end
                        active = next
                    }
                }
            }
        }
    }
}

private struct MarkdownGlyphMapping: ViewModifier {
    let row: Int?
    let viewportSize: CGSize
    var horizontalScopes: [MarkdownHorizontalScope] = []

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                    GeometryReader { geometry in
                        let viewportFrame = geometry.frame(in: .named("bailey.markdown.reader"))
                        let documentFrame = geometry.frame(in: .named("bailey.markdown.content"))
                        let intersection = viewportFrame.intersection(CGRect(origin: .zero, size: viewportSize))
                        let visible = !intersection.isNull && intersection.width > 0 && intersection.height > 0
                        let mapped = layouts.flatMap { entry in
                            let origin = geometry[entry.origin]
                            let viewportOrigin = CGPoint(x: origin.x + viewportFrame.minX,
                                                         y: origin.y + viewportFrame.minY)
                            let documentOrigin = CGPoint(x: origin.x + documentFrame.minX,
                                                         y: origin.y + documentFrame.minY)
                            var hits: [MarkdownGlyphHit] = []
                            markdownGlyphRuns(in: entry.layout) { run, mark, first, lineStart in
                                hits.append(MarkdownGlyphHit(
                                    mark: mark, first: first, run: run,
                                    viewportOrigin: viewportOrigin, documentOrigin: documentOrigin,
                                    isLink: run[MarkdownLinkGlyph.self] != nil,
                                    displayedLineStart: lineStart, horizontalScopes: horizontalScopes
                                ))
                            }
                            return hits
                        }
                        Color.clear.preference(
                            key: MarkdownReaderLayoutPreference.self,
                            value: MarkdownReaderLayout(visibleRows: visible ? Set(row.map { [$0] } ?? []) : [], hits: mapped)
                        )
                    }
                    .allowsHitTesting(false)
            }
    }
}

nonisolated struct MarkdownLinkGlyph: TextAttribute {}

/// The transparent AppKit cursor rects use SwiftUI's exact glyph layout and never own mouse clicks.
private struct MarkdownLinkCursor: ViewModifier {
    func body(content: Content) -> some View {
        content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { geometry in
                MarkdownLinkCursorRects(rects: layouts.flatMap { entry in
                    let origin = geometry[entry.origin]
                    return entry.layout.flatMap { line in
                        line.compactMap { run -> CGRect? in
                            guard run[MarkdownLinkGlyph.self] != nil else { return nil }
                            return run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                        }
                    }
                })
            }
        }
    }
}

private struct MarkdownLinkCursorRects: NSViewRepresentable {
    let rects: [CGRect]

    func makeNSView(context: Context) -> MarkdownCursorRectView {
        MarkdownCursorRectView()
    }

    func updateNSView(_ view: MarkdownCursorRectView, context: Context) {
        guard view.linkRects != rects else { return }
        view.linkRects = rects
        view.updateTrackingAreas()
    }

    static func dismantleNSView(_ view: MarkdownCursorRectView, coordinator: ()) {
        view.clearTracking()
    }
}

final class MarkdownCursorRectView: NSView {
    var linkRects: [CGRect] = []
    private weak var trackingHost: NSView?
    private var linkTrackingAreas: [NSTrackingArea] = []
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTrackingAreas()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { clearTracking() }
        super.viewWillMove(toWindow: newWindow)
    }

    func clearTracking() {
        if let trackingHost {
            linkTrackingAreas.forEach { trackingHost.removeTrackingArea($0) }
        }
        linkTrackingAreas.removeAll()
        trackingHost = nil
    }

    override func updateTrackingAreas() {
        clearTracking()
        var ancestor = superview
        while let view = ancestor, !(view is NSClipView) {
            ancestor = view.superview
        }
        if let host = (ancestor as? NSClipView)?.documentView ?? window?.contentView {
            trackingHost = host
            linkTrackingAreas = linkRects.map {
                NSTrackingArea(rect: convert($0, to: host),
                               options: [.activeInKeyWindow, .mouseEnteredAndExited,
                                         .mouseMoved, .cursorUpdate],
                               owner: self, userInfo: nil)
            }
            linkTrackingAreas.forEach(host.addTrackingArea)
        }
        super.updateTrackingAreas()
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.pointingHand.set() }
}

enum MarkdownReaderColors {
    static func theme(dark: Bool) -> GhosttyThemeDefinition {
        let _ = Theme.changes.revision
        return Theme.terminal(dark: dark)
    }

    static func background(dark: Bool) -> Color {
        Color(nsColor: theme(dark: dark).backgroundNSColor)
    }
    static func text(dark: Bool) -> Color {
        Color(nsColor: theme(dark: dark).foregroundNSColor)
    }
    static func link(dark: Bool) -> Color {
        Color(nsColor: theme(dark: dark).accentNSColor)
    }
    static func muted(dark: Bool) -> Color {
        Color(nsColor: theme(dark: dark).surfaceNSColor(elevation: 0.045))
    }
    static func secondary(dark: Bool) -> Color {
        Color(nsColor: theme(dark: dark).surfaceNSColor(elevation: 0.75))
    }
    static func border(dark: Bool) -> Color {
        Color(nsColor: theme(dark: dark).surfaceNSColor(elevation: 0.21))
    }
}

private extension MarkdownAlert {
    var title: LocalizedStringResource {
        switch self {
        case .note: LocalizedStringResource("Note", table: "Editor")
        case .tip: LocalizedStringResource("Tip", table: "Editor")
        case .important: LocalizedStringResource("Important", table: "Editor")
        case .warning: LocalizedStringResource("Warning", table: "Editor")
        case .caution: LocalizedStringResource("Caution", table: "Editor")
        }
    }

    var symbol: String {
        switch self {
        case .note: "info.circle"
        case .tip: "lightbulb"
        case .important: "exclamationmark.circle"
        case .warning: "exclamationmark.triangle"
        case .caution: "stop.circle"
        }
    }

    func tint(dark: Bool) -> Color {
        let rgb: UInt32 = switch self {
        case .note: dark ? 0x4493F8 : 0x0969DA
        case .tip: dark ? 0x3FB950 : 0x1A7F37
        case .important: dark ? 0xAB7DF8 : 0x8250DF
        case .warning: dark ? 0xD29922 : 0x9A6700
        case .caution: dark ? 0xF85149 : 0xD1242F
        }
        return Color(red: Double((rgb >> 16) & 255) / 255,
                     green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }
}

struct MarkdownNativeBlockView: View {
    @Environment(\.panelFontScale) private var fontScale
    @Environment(\.markdownFootnoteFragments) private var footnoteFragments
    let block: MarkdownNativeBlock
    let resource: PreviewResource
    let assetRefresh: UInt
    var anchor: String? = nil
    var headingIdentity: MarkdownDocument.HeadingIdentity?
    var collapsed = false
    var onToggleHeading: (MarkdownDocument.HeadingIdentity) -> Void = { _ in }
    @Environment(\.markdownHeadingNames) private var headingNames
    @Environment(\.markdownCanToggleDetails) private var isCurrent
    @State private var headingHovered = false
    @FocusState private var headingLinkFocused: Bool
    @FocusState private var headingFoldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private static let headingSizes: [CGFloat] = [32, 24, 20, 16, 14, 12]

    private static func headingSize(_ level: Int) -> CGFloat {
        headingSizes[max(1, min(level, 6)) - 1]
    }

    var body: some View {
        switch block {
        case .heading(let level, let inline, let source):
            let anchor = anchor ?? source.flatMap { headingNames[$0.location] }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if let anchor {
                        ZStack {
                            Button {
                                guard isCurrent?() != false else { return }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("#" + anchor, forType: .string)
                            } label: {
                                Rectangle()
                                    .fill(.white.opacity(0.001))
                                    .frame(width: 20, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Copy heading link")
                            .accessibilityLabel("Copy heading link")
                            .accessibilityIdentifier("bailey.markdown.anchor.\(anchor)")
                            .focused($headingLinkFocused)

                            Image(systemName: "link")
                                .font(.system(size: 13))
                                .foregroundStyle(MarkdownReaderColors.secondary(dark: colorScheme == .dark))
                                .opacity(headingHovered || headingLinkFocused ? 1 : 0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .frame(width: 20, height: 24)
                        .overlay {
                            GeometryReader { geometry in
                                MarkdownLinkCursorRects(rects: [
                                    CGRect(origin: .zero, size: geometry.size)
                                ])
                                .accessibilityHidden(true)
                            }
                        }
                    }
                    Group {
                        if MarkdownMixedParagraph.containsEmbedded(inline) {
                            MarkdownMixedParagraph(inline: inline, resource: resource,
                                                   assetRefresh: assetRefresh,
                                                   formulaFontSize: Self.headingSize(level))
                        } else {
                            MarkdownNativeText.make(inline, fontScale: fontScale, fragments: footnoteFragments).pointerStyle(.horizontalText)
                        }
                    }
                        .font(.system(size: Self.headingSize(level) * fontScale, weight: .semibold))
                        .foregroundStyle(level == 6
                            ? MarkdownReaderColors.secondary(dark: colorScheme == .dark)
                            : MarkdownReaderColors.text(dark: colorScheme == .dark))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier(anchor.map { "bailey.markdown.heading.\($0)" } ?? "")
                    if let headingIdentity {
                        Button { onToggleHeading(headingIdentity) } label: {
                            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focused($headingFoldFocused)
                        .opacity(headingHovered || headingFoldFocused ? 1 : 0.001)
                        .pointerStyle(.link)
                        .help(collapsed ? String(localized: "Expand section", table: "Editor")
                                        : String(localized: "Collapse section", table: "Editor"))
                        .accessibilityLabel(collapsed ? String(localized: "Expand section", table: "Editor")
                                                       : String(localized: "Collapse section", table: "Editor"))
                        .accessibilityValue(collapsed ? String(localized: "Collapsed", table: "Editor")
                                                       : String(localized: "Expanded", table: "Editor"))
                        .accessibilityIdentifier("bailey.markdown.fold.\(headingIdentity.anchor)")
                    }
                }
                .contentShape(Rectangle())
                .onHover { headingHovered = $0 }
                .padding(.leading, -20)
                if level <= 2 { Divider() }
            }
            .padding(.top, 8)
            .modifier(MarkdownEmbeddedSourceMapping(source: source.map {
                NSRange(location: $0.location, length: min(1, $0.length))
            }))
        case .paragraph(let inline):
            if MarkdownMixedParagraph.containsEmbedded(inline) {
                MarkdownMixedParagraph(inline: inline, resource: resource, assetRefresh: assetRefresh)
            } else {
                MarkdownNativeText.make(inline, fontScale: fontScale, fragments: footnoteFragments)
                    .fixedSize(horizontal: false, vertical: true)
                    .pointerStyle(.horizontalText)
            }
        case .image(let source, let alt, let range):
            if let url = MarkdownNavigation.documentURL(source) {
                MarkdownResourceImage(url: url, alt: alt, resource: resource,
                                      refresh: assetRefresh, sourceRange: range)
            } else {
                MarkdownFindFallbackText(text: alt, source: range).foregroundStyle(.secondary)
                    .modifier(MarkdownFindFallbackReport(source: range, text: alt))
            }
        case .quote(let blocks):
            quotation(blocks)
        case .alert(let alert, let blocks):
            quotation(blocks, alert: alert)
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(items.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let checked = items[index].checked {
                            Image(systemName: checked ? "checkmark.square" : "square")
                                .accessibilityLabel(checked ? "Completed" : "Incomplete")
                        } else {
                            Text(verbatim: ordered ? "\(start + index)." : "•")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(items[index].blocks.indices, id: \.self) { blockIndex in
                                MarkdownNativeBlockView(block: items[index].blocks[blockIndex],
                                                        resource: resource, assetRefresh: assetRefresh)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.leading, 16)
        case .table(let head, let rows, let alignments):
            MarkdownHorizontalScroll {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(head.indices, id: \.self) { index in
                            cell(head[index], alignment: aligned(at: index, in: alignments), header: true)
                        }
                    }
                    ForEach(rows.indices, id: \.self) { row in
                        GridRow {
                            ForEach(rows[row].indices, id: \.self) { column in
                                cell(rows[row][column],
                                     alignment: aligned(at: column, in: alignments), header: false)
                            }
                        }
                        .background(!row.isMultiple(of: 2)
                            ? MarkdownReaderColors.muted(dark: colorScheme == .dark)
                            : MarkdownReaderColors.background(dark: colorScheme == .dark))
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(MarkdownReaderColors.border(dark: colorScheme == .dark))
                }
            }
        case .code(let source, let language, let sourceRuns):
            MarkdownCodeBlockView(source: source, language: language, sourceRuns: sourceRuns)
        case .mermaid(let source, let line, let range):
            MarkdownMermaidView(source: source, line: line, sourceRange: range)
        case .mathBlock(let latex, let source):
            MarkdownFormulaView(latex: latex, display: true, source: source)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .center)
        case .html(let nodes):
            MarkdownHTMLContent(nodes: nodes, resource: resource, assetRefresh: assetRefresh)
        case .rawHTML(let text, let source):
            MarkdownNativeText.make([.text(text, source: source)], fontScale: fontScale)
                .panelFont(size: 14, design: .monospaced)
                .foregroundStyle(.secondary).pointerStyle(.horizontalText)
        case .rule:
            Divider()
        }
    }

    private func aligned(at index: Int, in alignments: [MarkdownColumnAlignment]) -> Alignment {
        guard alignments.indices.contains(index) else { return .leading }
        return alignments[index].viewAlignment
    }

    private func quotation(_ blocks: [MarkdownNativeBlock], alert: MarkdownAlert? = nil) -> some View {
        let dark = colorScheme == .dark
        let tint = alert?.tint(dark: dark) ?? MarkdownReaderColors.border(dark: dark)
        return VStack(alignment: .leading, spacing: 8) {
            if let alert {
                Label {
                    Text(alert.title)
                } icon: {
                    Image(systemName: alert.symbol).accessibilityHidden(true)
                }
                .fontWeight(.semibold)
                .foregroundStyle(tint)
                .accessibilityAddTraits(.isHeader)
            }
            ForEach(blocks.indices, id: \.self) { index in
                MarkdownNativeBlockView(block: blocks[index], resource: resource,
                                        assetRefresh: assetRefresh)
            }
        }
        .foregroundStyle(alert == nil ? MarkdownReaderColors.secondary(dark: dark)
                                      : MarkdownReaderColors.text(dark: dark))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 20)
        .overlay(alignment: .leading) {
            tint.frame(width: 4).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func cell(_ inline: [MarkdownInline], alignment: Alignment, header: Bool) -> some View {
        Group {
            if MarkdownMixedParagraph.containsEmbedded(inline) {
                MarkdownMixedParagraph(inline: inline, resource: resource,
                                       assetRefresh: assetRefresh)
            } else {
                MarkdownNativeText.make(inline, fontScale: fontScale, fragments: footnoteFragments)
                    .pointerStyle(.horizontalText)
            }
        }
            .fontWeight(header ? .semibold : .regular)
            .monospacedDigit()
            .accessibilityAddTraits(header ? .isHeader : [])
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(minWidth: 64, maxWidth: .infinity, alignment: alignment)
            .overlay(alignment: .trailing) {
                MarkdownReaderColors.border(dark: colorScheme == .dark).frame(width: 1)
            }
            .overlay(alignment: .bottom) {
                MarkdownReaderColors.border(dark: colorScheme == .dark).frame(height: 1)
            }
    }
}


struct MarkdownMixedParagraph: View {
    @Environment(\.panelFontScale) private var fontScale
    @Environment(\.markdownFootnoteFragments) private var footnoteFragments
    @Environment(\.openURL) private var openURL
    private enum Segment {
        case text([MarkdownInline])
        case image(String, String, source: NSRange?, link: URL?)
        case math(String, display: Bool, source: NSRange?, link: URL?)
        case html([MarkdownHTML], link: URL?)
        case lineBreak

        var role: MarkdownRichParagraphLayout.Role {
            switch self {
            case .lineBreak: .lineBreak
            case .math(_, true, _, _): .block
            case .html(let nodes, _): MarkdownHTML.isInline(nodes) ? .inline : .block
            default: .inline
            }
        }
    }

    let inline: [MarkdownInline]
    let resource: PreviewResource
    let assetRefresh: UInt
    var formulaFontSize: CGFloat? = nil

    static func containsEmbedded(_ nodes: [MarkdownInline]) -> Bool {
        nodes.contains { node in
            switch node {
            case .math, .image, .html: true
            case .strong(let children), .emphasis(let children), .strike(let children),
                 .format(_, let children), .link(_, let children, _): containsEmbedded(children)
            default: false
            }
        }
    }

    private var segments: [Segment] {
        var result: [Segment] = []
        var text: [MarkdownInline] = []
        func flush() {
            if !text.isEmpty { result.append(.text(text)); text.removeAll() }
        }
        func collect(_ nodes: [MarkdownInline], link: URL? = nil,
                     decorated: @escaping (MarkdownInline) -> MarkdownInline) {
            for node in nodes {
                switch node {
                case .image(let source, let alt, let range):
                    flush()
                    result.append(.image(source, alt, source: range, link: link))
                case .math(let latex, let display, let source):
                    flush()
                    result.append(.math(latex, display: display, source: source, link: link))
                case .html(let nodes):
                    flush()
                    result.append(.html(nodes, link: link))
                case .lineBreak:
                    flush()
                    result.append(.lineBreak)
                case .format(let style, let children):
                    collect(children, link: link) { decorated(.format(style, [$0])) }
                case .strong(let children):
                    collect(children, link: link) { decorated(.strong([$0])) }
                case .emphasis(let children):
                    collect(children, link: link) { decorated(.emphasis([$0])) }
                case .strike(let children):
                    collect(children, link: link) { decorated(.strike([$0])) }
                case .link(let destination, let children, let source):
                    collect(children, link: MarkdownNavigation.documentURL(destination) ?? link) { decorated(.link(destination, [$0], source: source)) }
                default:
                    text.append(decorated(node))
                }
            }
        }
        collect(inline, decorated: { $0 })
        flush()
        return result
    }

    var body: some View {
        let segments = segments
        MarkdownRichParagraphLayout(lineSpacing: 4 * fontScale) {
            ForEach(segments.indices, id: \.self) { index in
                content(segments[index])
                    .layoutValue(key: MarkdownRichParagraphLayout.RoleKey.self, value: segments[index].role)
            }
        }
    }

    @ViewBuilder
    private func content(_ segment: Segment) -> some View {
        switch segment {
        case .text(let inlines):
            MarkdownNativeText.make(inlines, fontScale: fontScale, fragments: footnoteFragments)
                .fixedSize(horizontal: false, vertical: true)
                .pointerStyle(.horizontalText)
        case .image(let source, let alt, let range, let link):
            if let url = MarkdownNavigation.documentURL(source) {
                MarkdownResourceImage(url: url, alt: alt, resource: resource, refresh: assetRefresh,
                                      sourceRange: range, link: link)
            } else {
                MarkdownNativeImage(picture: nil, alt: alt, url: nil, link: link, sourceRange: range)
            }
        case .math(let latex, let display, let source, let link):
            let formula = MarkdownFormulaView(latex: latex, display: display,
                                              fontSize: formulaFontSize, source: source)
            if let link {
                Button { openURL(link) } label: { formula }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
            } else {
                formula
            }
        case .html(let nodes, let link):
            VStack(alignment: .leading, spacing: 4 * fontScale) {
                MarkdownHTMLContent(nodes: nodes, resource: resource, assetRefresh: assetRefresh, linkTarget: link)
            }
        case .lineBreak:
            Text(verbatim: " ").hidden()
        }
    }
}

/// Keep a single mounted view per rich segment. Native Text still wraps its own
/// glyphs; only the placement of independent images, formulas and text runs is ours.
private struct MarkdownRichParagraphLayout: Layout {
    enum Role { case inline, block, lineBreak }
    struct RoleKey: LayoutValueKey {
        static let defaultValue: Role = .inline
    }

    let lineSpacing: CGFloat

    private func arrange(width: CGFloat?, subviews: Subviews) -> (CGSize, [CGRect]) {
        let limit = width.map { max(0, $0) } ?? .infinity
        var frames = Array(repeating: CGRect.zero, count: subviews.count)
        var row: [(index: Int, x: CGFloat, size: CGSize, baseline: CGFloat)] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var usedWidth: CGFloat = 0
        var hasLine = false

        func flush() {
            guard !row.isEmpty else { return }
            if hasLine { y += lineSpacing }
            for item in row {
                frames[item.index] = CGRect(origin: CGPoint(x: item.x, y: y + ascent - item.baseline),
                                             size: item.size)
            }
            y += ascent + descent
            usedWidth = max(usedWidth, x)
            hasLine = true
            row.removeAll(keepingCapacity: true)
            x = 0
            ascent = 0
            descent = 0
        }

        for index in subviews.indices {
            let view = subviews[index]
            let role = view[RoleKey.self]
            if role == .lineBreak {
                if row.isEmpty {
                    if hasLine { y += lineSpacing }
                    y += view.sizeThatFits(.unspecified).height
                    hasLine = true
                } else {
                    flush()
                }
                continue
            }

            let ideal = view.sizeThatFits(.unspecified)
            let offered = min(ideal.width, limit)
            if role == .block || (!row.isEmpty && x + offered > limit) { flush() }
            let dimensions = view.dimensions(in: ProposedViewSize(width: offered, height: nil))
            let size = CGSize(width: dimensions.width, height: dimensions.height)
            let baseline = dimensions[VerticalAlignment.firstTextBaseline]
            row.append((index, x, size, baseline))
            x += size.width
            ascent = max(ascent, baseline)
            descent = max(descent, size.height - baseline)
            if role == .block { flush() }
        }
        flush()
        return (CGSize(width: usedWidth, height: y), frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).0
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (_, frames) = arrange(width: bounds.width, subviews: subviews)
        for index in subviews.indices {
            let frame = frames[index]
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                 anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

private struct MarkdownCodeBlockView: View {
    let source: String
    let language: String?
    let sourceRuns: [MarkdownSourceRun]
    @State private var hovering = false
    @State private var copied = false
    @FocusState private var copyFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        MarkdownHorizontalScroll {
            MarkdownCodeText(source: source, language: language, sourceRuns: sourceRuns)
                .padding(16)
        }
        .overlay(alignment: .topTrailing) {
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(source, forType: .string)
            } label: {
                Image(systemName: copied ? "checkmark" : "document.on.document")
                    .frame(width: 28, height: 26)
            }
            .buttonStyle(.plain)
            .controlSize(.small)
            .foregroundStyle(MarkdownReaderColors.secondary(dark: colorScheme == .dark)
                .opacity(hovering || copyFocused ? 1 : 0.001))
            .background(MarkdownReaderColors.background(dark: colorScheme == .dark)
                            .opacity(hovering || copyFocused ? 1 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(MarkdownReaderColors.border(dark: colorScheme == .dark)
                        .opacity(hovering || copyFocused ? 1 : 0))
            }
            .accessibilityLabel("Copy")
            .accessibilityValue(copied ? "Copied" : "Ready")
            .help(copied ? "Copied" : "Copy code")
            .focused($copyFocused)
            .pointerStyle(.link)
            .padding(7)
        }
        .background(MarkdownReaderColors.muted(dark: colorScheme == .dark),
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if !inside { copied = false }
        }
        .onChange(of: source) { _, _ in copied = false }
    }
}

struct MarkdownCodeText: View {
    @Environment(\.panelFontScale) private var fontScale
    struct Request: Hashable {
        let source: String
        let language: String?
    }

    private struct Rendered {
        let request: Request
        let value: AttributedString
    }

    let source: String
    let language: String?
    let sourceRuns: [MarkdownSourceRun]
    @State private var rendered: Rendered?

    init(source: String, language: String?, sourceRuns: [MarkdownSourceRun]) {
        // The last LF terminates the code line rather than adding another row.
        let visible = source.last == "\n" ? String(source.dropLast()) : source
        self.source = visible
        self.language = language
        self.sourceRuns = sourceRuns.last?.displayed.location == visible.utf16.count
            ? Array(sourceRuns.dropLast()) : sourceRuns
    }

    private var request: Request { Request(source: source, language: language) }

    private var mappedText: Text {
        let text: Text
        if let rendered, rendered.request == request {
            text = Text(rendered.value)
        } else {
            text = Text(verbatim: source)
        }
        guard let first = sourceRuns.first, let last = sourceRuns.last else { return text }
        let sourceRange = NSRange(location: first.original.location,
                                  length: NSMaxRange(last.original) - first.original.location)
        let code = source as NSString
        var lineStarts = [0]
        for offset in 0..<code.length where code.character(at: offset) == 10 {
            lineStarts.append(offset + 1)
        }
        return text.customAttribute(MarkdownSourceGlyph(
            source: sourceRange, displayLength: code.length, sourceRuns: sourceRuns,
            displayedLineStarts: lineStarts
        ))
    }

    var body: some View {
        mappedText
        .panelFont(size: 13.6, design: .monospaced)
        .lineSpacing(3 * fontScale)
        .pointerStyle(.horizontalText)
        .task(id: request) {
            rendered = nil
            guard let value = await Self.highlight(source, language: language),
                  !Task.isCancelled else { return }
            rendered = Rendered(request: request, value: value)
        }
    }

    /// Reuse the editor's Tree-sitter grammars, query cache and Diff capture pipeline.
    /// Large code blocks remain readable without forcing a full syntax parse.
    static func highlight(_ source: String, language marker: String?) async -> AttributedString? {
        guard source.utf8.count <= 1 << 20,
              let marker, let language = SyntaxHighlighting.language(forInjectionName: marker),
              let grammarIndex = language.grammarIndex else { return nil }
        let data = SyntaxHighlighting.highlightsData(for: language)
        guard let query = await HighlightQueryCache.shared.query(for: language, data: data)
        else { return nil }
        let context = DiffHighlightContext(grammarIndex: grammarIndex, query: query)
        let sourceParser = DiffSyntaxSource()
        let captures = await sourceParser.captures(
            text: source, context: context,
            ranges: [NSRange(location: 0, length: source.utf16.count)]
        )
        guard !Task.isCancelled else { return nil }
        let attributed = NSMutableAttributedString(string: source)
        for run in DiffSyntaxHighlighter.colors(for: captures) {
            attributed.addAttribute(.foregroundColor, value: run.color, range: run.range)
        }
        return AttributedString(attributed)
    }
}

/// Compose adjacent AST inline fragments as one Text so selection remains native.
struct MarkdownNativeText {
    private let fragments: [MarkdownFootnoteAnchor: String]
    private var highlightColor: Color { Color(nsColor: Theme.accent).opacity(0.25) }

    static func make(_ nodes: [MarkdownInline], fontScale: CGFloat = 1, highlighted: Bool = false,
                     fragments: [MarkdownFootnoteAnchor: String] = [:]) -> Text {
        Self(fragments: fragments).make(nodes, fontScale: fontScale, highlighted: highlighted)
    }

    static func attributed(_ nodes: [MarkdownInline], fontScale: CGFloat = 1,
                           fragments: [MarkdownFootnoteAnchor: String] = [:]) -> AttributedString {
        Self(fragments: fragments).attributed(nodes, fontScale: fontScale)
    }

    private func make(_ nodes: [MarkdownInline], fontScale: CGFloat, highlighted: Bool) -> Text {
        nodes.reduce(Text(verbatim: "")) { $0 + part($1, fontScale: fontScale, highlighted: highlighted) }
    }

    private func plain(_ value: String, highlighted: Bool) -> Text {
        guard highlighted else { return Text(verbatim: value) }
        var text = AttributedString(value)
        text.backgroundColor = highlightColor
        return Text(text)
    }

    private func formatted(_ text: Text, style: MarkdownInline.Format, fontScale: CGFloat) -> Text {
        switch style {
        case .bold: text.bold()
        case .italic: text.italic()
        case .strikethrough: text.strikethrough()
        case .monospaced: text.font(.system(size: 13.5 * fontScale, design: .monospaced))
        case .underline: text.underline()
        case .superscript: text.font(.system(size: 10.5 * fontScale)).baselineOffset(5 * fontScale)
        case .subscriptText: text.font(.system(size: 10.5 * fontScale)).baselineOffset(-3 * fontScale)
        case .small: text.font(.system(size: 12 * fontScale))
        case .highlighted: text
        }
    }

    private func part(_ node: MarkdownInline, fontScale: CGFloat, highlighted: Bool) -> Text {
        switch node {
        case .text(let content, let source):
            let text = plain(content, highlighted: highlighted)
            if let source {
                return text.customAttribute(
                    MarkdownSourceGlyph(source: source, displayLength: content.utf16.count)
                )
            }
            return text
        case .code(let content, let source):
            var attributes = attributed([node], fontScale: fontScale)
            if highlighted { attributes.backgroundColor = highlightColor }
            let text = Text(attributes)
            guard let source else { return text }
            return text.customAttribute(
                MarkdownSourceGlyph(source: source, displayLength: content.utf16.count)
            )
        case .emphasis(let children):
            return make(children, fontScale: fontScale, highlighted: highlighted).italic()
        case .strong(let children):
            return make(children, fontScale: fontScale, highlighted: highlighted).bold()
        case .strike(let children):
            return make(children, fontScale: fontScale, highlighted: highlighted).strikethrough()
        case .link(let destination, let children, _):
            guard let url = MarkdownNavigation.documentURL(destination) else { return make(children, fontScale: fontScale, highlighted: highlighted) }
            return linkedText(children, url: url, fontScale: fontScale, highlighted: highlighted)
        case .footnote(let link, let source):
            return make(link.inlines(source: source, fragments: fragments),
                        fontScale: fontScale, highlighted: highlighted)
        case .image(_, let alt, let source):
            let text = plain(alt, highlighted: highlighted)
            guard let source, !alt.isEmpty else { return text }
            return text.customAttribute(MarkdownSourceGlyph(
                source: source, displayLength: alt.utf16.count
            ))
        case .math(let latex, let display, _):
            return Text(verbatim: display ? "$$\(latex)$$" : "$\(latex)$")
        case .format(let style, let children):
            return formatted(make(children, fontScale: fontScale, highlighted: highlighted || style == .highlighted),
                             style: style, fontScale: fontScale)
        case .html(let nodes):
            return Text(verbatim: MarkdownSelectionText.plainHTMLText(nodes))
        case .lineBreak:
            return Text(verbatim: "\n")
        }
    }

    private func linkedText(_ nodes: [MarkdownInline], url: URL, fontScale: CGFloat,
                                   highlighted: Bool) -> Text {
        var linked = attributed(nodes, fontScale: fontScale)
        if highlighted { linked.backgroundColor = highlightColor }
        linked.link = url
        let text = Text(linked).customAttribute(MarkdownLinkGlyph())
        var runs: [MarkdownSourceRun] = []
        var position = 0
        collectSourceRuns(nodes, position: &position, runs: &runs)
        guard let first = runs.first, let last = runs.last else { return text }
        let source = NSRange(location: first.original.location,
                             length: NSMaxRange(last.original) - first.original.location)
        return text.customAttribute(MarkdownSourceGlyph(
            source: source, displayLength: position, sourceRuns: runs
        ))
    }

    private func collectSourceRuns(_ nodes: [MarkdownInline], position: inout Int,
                                          runs: inout [MarkdownSourceRun]) {
        for node in nodes {
            switch node {
            case .text(let value, let source), .code(let value, let source):
                let length = value.utf16.count
                if let source, length > 0 {
                    runs.append(MarkdownSourceRun(displayed: NSRange(location: position, length: length),
                                                   original: source))
                }
                position += length
            case .strong(let children), .emphasis(let children), .strike(let children),
                 .format(_, let children), .link(_, let children, _):
                collectSourceRuns(children, position: &position, runs: &runs)
            case .footnote(let link, let source):
                collectSourceRuns(link.labelNodes(source: source), position: &position, runs: &runs)
            case .image(_, let alt, _):
                position += alt.utf16.count
            case .math(let latex, let display, _):
                position += latex.utf16.count + (display ? 4 : 2)
            case .html(let nodes):
                position += MarkdownSelectionText.plainHTMLText(nodes).utf16.count
            case .lineBreak:
                position += 1
            }
        }
    }

    private func attributed(_ nodes: [MarkdownInline], fontScale: CGFloat) -> AttributedString {
        nodes.reduce(into: AttributedString()) { result, node in
            var part: AttributedString
            switch node {
            case .text(let value, _):
                part = AttributedString(value)
            case .html(let nodes):
                part = AttributedString(MarkdownSelectionText.plainHTMLText(nodes))
            case .code(let value, _):
                part = AttributedString(value)
                add(.code, to: &part)
                part.backgroundColor = Color.primary.opacity(0.08)
            case .strong(let children):
                part = attributed(children, fontScale: fontScale)
                add(.stronglyEmphasized, to: &part)
            case .emphasis(let children):
                part = attributed(children, fontScale: fontScale)
                add(.emphasized, to: &part)
            case .strike(let children):
                part = attributed(children, fontScale: fontScale)
                add(.strikethrough, to: &part)
            case .format(let style, let children):
                part = attributed(children, fontScale: fontScale)
                switch style {
                case .bold: add(.stronglyEmphasized, to: &part)
                case .italic: add(.emphasized, to: &part)
                case .strikethrough: add(.strikethrough, to: &part)
                case .monospaced: add(.code, to: &part)
                case .underline: part.underlineStyle = .single
                case .superscript:
                    part.font = .system(size: 10.5 * fontScale)
                    part.baselineOffset = 5 * fontScale
                case .subscriptText:
                    part.font = .system(size: 10.5 * fontScale)
                    part.baselineOffset = -3 * fontScale
                case .small:
                    part.font = .system(size: 12 * fontScale)
                case .highlighted: part.backgroundColor = highlightColor
                }
            case .link(let destination, let children, _):
                part = attributed(children, fontScale: fontScale)
                part.link = MarkdownNavigation.documentURL(destination)
            case .footnote(let link, let source):
                part = attributed(link.inlines(source: source, fragments: fragments), fontScale: fontScale)
            case .image(_, let alt, _):
                part = AttributedString(alt)
            case .math(let latex, let display, _):
                part = AttributedString(display ? "$$\(latex)$$" : "$\(latex)$")
            case .lineBreak:
                part = AttributedString("\n")
            }
            result += part
        }
    }

    private func add(_ intent: InlinePresentationIntent, to text: inout AttributedString) {
        for run in text.runs {
            text[run.range].inlinePresentationIntent =
                (run.inlinePresentationIntent ?? []).union(intent)
        }
    }
}

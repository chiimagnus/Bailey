import SwiftUI

private struct MarkdownResourceRefreshKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> (revision: UInt, resource: PreviewResource))? = nil
}

extension EnvironmentValues {
    var markdownResourceRefresh: (@MainActor () -> (revision: UInt, resource: PreviewResource))? {
        get { self[MarkdownResourceRefreshKey.self] }
        set { self[MarkdownResourceRefreshKey.self] = newValue }
    }
}

struct MarkdownFilePreview: View {
    let file: FileTab
    let directory: String?
    let onOpenLink: (URL) async -> Bool
    var onLocateSource: (Int) -> Void = { _ in }
    var canFocus: () -> Bool = { true }
    var onFocused: () -> Void = {}

    @State private var consumer = UUID()

    var body: some View {
        let request = file.textPreviewRequestID
        let target = file.fileContentRevision
        Group {
            if let parsed = file.markdownSnapshot, parsed.target == target {
                MarkdownPreview(
                    document: parsed.document, revision: parsed.request,
                    resource: file.previewResource(in: directory),
                    detailsState: file.markdownDetailsState,
                    isCurrent: { file.currentMarkdownSnapshot === parsed },
                    collapsedHeadings: file.markdownCollapsedHeadings,
                    onToggleHeading: { heading in
                        guard file.currentMarkdownSnapshot === parsed else { return }
                        if !file.markdownCollapsedHeadings.insert(heading).inserted {
                            file.markdownCollapsedHeadings.remove(heading)
                        }
                    },
                    onRevealHeading: { heading in
                        guard file.currentMarkdownSnapshot === parsed else { return }
                        file.markdownCollapsedHeadings.remove(heading)
                    },
                    restoredSourceOffset: parsed.request == request ? file.markdownReadingOffset : nil,
                    synchronizedSourceOffset: parsed.request == request
                        ? file.markdownSourceOffset : nil,
                    restoredViewportY: file.markdownReadingViewportY,
                    onReadingSourceAnchor: { offset, viewportY in
                        guard file.currentMarkdownSnapshot === parsed else { return }
                        file.markdownReadingOffset = offset
                        file.markdownReadingViewportY = viewportY
                    },
                    onReaderSourceScroll: { offset in
                        followReader(offset: offset, snapshot: parsed)
                    },
                    onLocateSource: { offset in
                        guard file.currentMarkdownSnapshot === parsed else { return }
                        onLocateSource(offset)
                    },
                    openLink: { url in
                        guard file.currentMarkdownSnapshot === parsed else { return false }
                        return await onOpenLink(url)
                    },
                    navigation: parsed.request == request
                        ? Binding(get: { file.currentMarkdownSnapshot === parsed ? file.readyMarkdownFragment : nil },
                                  set: { _ in
                                      if file.currentMarkdownSnapshot === parsed { file.pendingMarkdownFragment = nil }
                                  })
                        : .constant(nil),
                    onFindMounted: { find, mounted in
                        if mounted { file.markdownFind = find }
                        else if file.markdownFind === find { file.markdownFind = nil }
                    },
                    canFocus: canFocus, onFocused: onFocused
                )
                .id("\(target)-\(directory ?? "")")
                // Observe refresh at the referenced resource, not the document's lazy layout.
                .environment(\.markdownResourceRefresh, {
                    (file.previewAssetRevision, file.previewResource(in: directory))
                })
            } else if file.markdownFailed {
                ContentUnavailableView(String(localized: "Could not render Markdown.", table: "Editor"), systemImage: "doc.text")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { file.retainMarkdown(consumer) }
        .onChange(of: request) { _, _ in file.refreshMarkdown(for: consumer) }
        .onDisappear { file.releaseMarkdown(consumer) }
    }

    private func followReader(offset: Int, snapshot: FileTab.MarkdownSnapshot) {
        guard file.currentMarkdownSnapshot === snapshot else { return }
        file.pendingMarkdownSource = (request: snapshot.request, offset: offset, focus: false)
        file.editorCoordinator?.consumePendingMarkdownSource()
    }
}

struct MarkdownOutlineView: View {
    let file: FileTab
    var usesSource = true
    var availableSize: CGSize? = nil
    let onChoose: (MarkdownDocument.OutlineHeading) -> Void
    let onDismiss: () -> Void

    @State private var cursor: Int?
    @State private var currentSection: Int?
    @State private var hovered: MarkdownDocument.HeadingIdentity?
    @State private var consumer = UUID()
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private let rowHeight: CGFloat = 27
    private let listPadding: CGFloat = 6

    var body: some View {
        let snapshot = file.currentMarkdownSnapshot
        let headings = snapshot?.document.headingOutline ?? []
        let theme = MarkdownReaderColors.theme(dark: colorScheme == .dark)
        let foreground = Color(nsColor: theme.foregroundNSColor)
        let secondary = Color(nsColor: theme.surfaceNSColor(elevation: 0.73))
        let accent = Color(nsColor: theme.accentNSColor)
        let hoverFill = foreground.opacity(0.12)
        let width = min(336, max(220, (availableSize?.width ?? 360) - 24))
        let heightLimit = min(300, max(96, (availableSize?.height ?? 600) - 90))

        let candidate = cursor ?? currentSection ?? 0
        Group {
            if file.markdownFailed {
                status(Text("Could not render Markdown.", tableName: "Editor").foregroundStyle(secondary))
            } else if snapshot == nil {
                status(ProgressView().controlSize(.small))
            } else if headings.isEmpty {
                status(Text("No headings", tableName: "Editor").foregroundStyle(secondary))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(headings.indices, id: \.self) { index in
                                let heading = headings[index]
                                let selected = candidate == index
                                let current = currentSection == index
                                let over = hovered == heading.id
                                let title = heading.title.isEmpty
                                    ? String(localized: "Untitled Heading", table: "Editor") : heading.title
                                Button { choose(heading, snapshot: snapshot) } label: {
                                    Text(verbatim: title)
                                        .font(.system(size: 12, weight: heading.level == 1 ? .semibold : .regular))
                                        .lineLimit(1)
                                        .padding(.leading, 10 + CGFloat(heading.level - 1) * 11)
                                        .padding(.trailing, 20)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .frame(height: rowHeight)
                                        .background(over ? hoverFill : selected ? accent.opacity(0.14) : .clear,
                                                    in: RoundedRectangle(cornerRadius: 6))
                                        .overlay(alignment: .leading) {
                                            if selected {
                                                Capsule().fill(accent).frame(width: 2, height: 13)
                                                    .padding(.leading, 4)
                                                    .allowsHitTesting(false)
                                            }
                                        }
                                        .overlay(alignment: .trailing) {
                                            if current {
                                                Circle().fill(accent).frame(width: 5, height: 5)
                                                    .padding(.trailing, 9)
                                                    .allowsHitTesting(false)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .pointerStyle(.link)
                                .onHover { inside in
                                    if inside { hovered = heading.id }
                                    else if hovered == heading.id { hovered = nil }
                                }
                                .help(title)
                                .accessibilityLabel(title)
                                .accessibilityValue(current
                                    ? String(localized: "Current section, heading level \(heading.level)", table: "Editor")
                                    : String(localized: "Heading level \(heading.level)", table: "Editor"))
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .accessibilityIdentifier("bailey.markdown.outline.\(heading.anchor)")
                                .id(heading.id)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, listPadding)
                    }
                    .frame(height: min(heightLimit, CGFloat(headings.count) * rowHeight + 2 * listPadding))
                    .focusable()
                    .focused($focused)
                    .focusEffectDisabled()
                    .onKeyPress(.downArrow) { moveCursor(to: candidate + 1, count: headings.count) }
                    .onKeyPress(.upArrow) { moveCursor(to: candidate - 1, count: headings.count) }
                    .onKeyPress(.home) { moveCursor(to: 0, count: headings.count) }
                    .onKeyPress(.end) { moveCursor(to: headings.count - 1, count: headings.count) }
                    .onKeyPress(.escape) { onDismiss(); return .handled }
                    .onKeyPress(.return) {
                        guard headings.indices.contains(candidate) else { return .ignored }
                        choose(headings[candidate], snapshot: snapshot)
                        return .handled
                    }
                    .onChange(of: cursor) { _, next in
                        if let next, headings.indices.contains(next) { proxy.scrollTo(headings[next].id) }
                    }
                    .onChange(of: currentSection, initial: true) { _, index in
                        if cursor == nil, let index, headings.indices.contains(index) {
                            proxy.scrollTo(headings[index].id, anchor: .center)
                        }
                    }
                    .onAppear { focused = true }
                }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(foreground)
        .frame(width: width)
        .background {
            if !theme.isBaileyDefault { Color(nsColor: theme.surfaceNSColor(elevation: 0.055)) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Outline", tableName: "Editor"))
        .onAppear {
            file.retainMarkdown(consumer)
            observeLocation()
        }
        .onChange(of: usesSource) { _, _ in observeLocation() }
        .onChange(of: file.textPreviewRequestID) { _, _ in file.refreshMarkdown(for: consumer) }
        .onChange(of: snapshot?.request, initial: true) { _, _ in
            cursor = nil
            hovered = nil
            currentSection = Self.section(in: file, usesSource: usesSource)
        }
        .onDisappear {
            if file.markdownOutlineLocationObserver?.id == consumer { file.markdownOutlineLocationObserver = nil }
            file.releaseMarkdown(consumer)
        }
    }

    private func status<Content: View>(_ content: Content) -> some View {
        content.frame(maxWidth: .infinity, minHeight: 54)
            .focusable().focused($focused).focusEffectDisabled()
            .onKeyPress(.escape) { onDismiss(); return .handled }
            .onAppear { focused = true }
    }

    private func observeLocation() {
        let usesSource = self.usesSource
        let current = $currentSection
        let update = { [weak file] in
            guard let file else { return }
            let section = Self.section(in: file, usesSource: usesSource)
            if current.wrappedValue != section { current.wrappedValue = section }
        }
        file.markdownOutlineLocationObserver = (consumer, update)
        update()
    }

    private static func section(in file: FileTab, usesSource: Bool) -> Int? {
        guard let document = file.currentMarkdownSnapshot?.document else { return nil }
        let offset = (usesSource ? file.editorState.selectionLocation : file.markdownReadingOffset) ?? 0
        let headings = document.headingOutline
        if usesSource {
            // The reader can move footnotes to the end. Source always uses original offsets.
            return headings.indices.lazy.filter { headings[$0].identity.offset <= offset }.max {
                headings[$0].identity.offset < headings[$1].identity.offset
            }
        }
        guard let block = document.sourceIndex.block(atUTF16Offset: offset) else { return nil }
        var lower = 0, upper = headings.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let heading = headings[middle]
            if (heading.blockIndex, heading.identity.offset) <= (block, offset) { lower = middle + 1 }
            else { upper = middle }
        }
        return lower > 0 ? lower - 1 : nil
    }

    private func moveCursor(to index: Int, count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        hovered = nil
        cursor = min(max(0, index), count - 1)
        return .handled
    }

    private func choose(_ heading: MarkdownDocument.OutlineHeading, snapshot: FileTab.MarkdownSnapshot?) {
        guard let snapshot, file.currentMarkdownSnapshot === snapshot else { return }
        onChoose(heading)
    }
}

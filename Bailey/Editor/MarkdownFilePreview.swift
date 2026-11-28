import SwiftUI

struct MarkdownFilePreview: View {
    let file: FileTab
    let directory: String?
    let assetRefresh: UInt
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
                    resource: file.previewResource(in: directory), assetRefresh: assetRefresh,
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
                    restoredBlock: parsed.request == request
                        ? file.markdownReadingOffset.flatMap {
                            parsed.document.sourceIndex.block(atUTF16Offset: $0)
                        }
                        : nil,
                    sourceBlock: file.markdownScrollSyncEnabled && parsed.request == request
                        ? file.markdownSourceOffset.flatMap {
                            parsed.document.sourceIndex.block(atUTF16Offset: $0)
                        } : nil,
                    restoredSourceOffset: parsed.request == request ? file.markdownReadingOffset : nil,
                    synchronizedSourceOffset: file.markdownScrollSyncEnabled && parsed.request == request
                        ? file.markdownSourceOffset : nil,
                    restoredViewportY: file.markdownReadingViewportY,
                    onReadingPosition: { block in
                        guard file.currentMarkdownSnapshot === parsed,
                              parsed.document.blocks.indices.contains(block),
                              let source = parsed.document.blocks[block].sourceRange else { return }
                        file.markdownReadingOffset = source.location
                        file.markdownReadingViewportY = 0
                    },
                    onReaderScroll: { block in
                        guard parsed.document.blocks.indices.contains(block),
                              let source = parsed.document.blocks[block].sourceRange else { return }
                        followReader(offset: source.location, snapshot: parsed)
                    },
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
                        ? Binding(get: { file.currentMarkdownSnapshot === parsed ? file.pendingMarkdownFragment : nil },
                                  set: { if file.currentMarkdownSnapshot === parsed { file.pendingMarkdownFragment = $0 } })
                        : .constant(nil),
                    onFindMounted: { find, mounted in
                        if mounted { file.markdownFind = find }
                        else if file.markdownFind === find { file.markdownFind = nil }
                    },
                    canFocus: canFocus, onFocused: onFocused
                )
                .id("\(target)-\(directory ?? "")")
            } else if file.markdownFailed {
                ContentUnavailableView("Could not render Markdown.", systemImage: "doc.text")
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
        guard file.markdownScrollSyncEnabled, file.currentMarkdownSnapshot === snapshot else { return }
        file.pendingMarkdownSource = (request: snapshot.request, offset: offset, focus: false)
        file.editorCoordinator?.consumePendingMarkdownSource()
    }
}

struct MarkdownOutlineView: View {
    let file: FileTab
    let onChoose: (MarkdownDocument.OutlineHeading) -> Void
    let onDismiss: () -> Void

    @State private var selected: MarkdownDocument.HeadingIdentity?
    @State private var consumer = UUID()
    @FocusState private var focused: Bool

    private var headings: [MarkdownDocument.OutlineHeading] {
        file.currentMarkdownSnapshot?.document.headingOutline ?? []
    }

    var body: some View {
        let snapshot = file.currentMarkdownSnapshot
        VStack(alignment: .leading, spacing: 10) {
            Text("Outline", tableName: "Editor").font(.headline)
            if file.markdownFailed {
                ContentUnavailableView("Could not render Markdown.", systemImage: "doc.text")
            } else if snapshot == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if headings.isEmpty {
                ContentUnavailableView(String(localized: "No headings", table: "Editor"), systemImage: "list.bullet.indent")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(headings) { heading in
                                Button {
                                    guard file.currentMarkdownSnapshot === snapshot else { return }
                                    onChoose(heading)
                                } label: {
                                    HStack(spacing: 8) {
                                        Text("H\(heading.level)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(verbatim: heading.title.isEmpty ? "Untitled" : heading.title)
                                            .lineLimit(2)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.leading, CGFloat(heading.level - 1) * 12)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(selected == heading.id
                                        ? Color.accentColor.opacity(0.12) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Level \(heading.level), \(heading.title)")
                                .accessibilityIdentifier("bailey.markdown.outline.\(heading.anchor)")
                                .id(heading.id)
                            }
                        }
                    }
                    .focusable()
                    .focused($focused)
                    .onKeyPress(.downArrow) {
                        moveSelection(by: 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        moveSelection(by: -1)
                        return .handled
                    }
                    .onKeyPress(.return) {
                        if let heading = headings.first(where: { $0.id == selected }) { onChoose(heading) }
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        onDismiss()
                        return .handled
                    }
                    .onChange(of: selected) { _, next in
                        if let next { proxy.scrollTo(next, anchor: .center) }
                    }
                }
                .onAppear {
                    selected = headings.first?.id
                    focused = true
                }
            }
        }
        .padding(14)
        .frame(width: 320, height: 410)
        .onAppear { file.retainMarkdown(consumer) }
        .onChange(of: file.textPreviewRequestID) { _, _ in file.refreshMarkdown(for: consumer) }
        .onChange(of: file.currentMarkdownSnapshot?.request) { _, _ in selected = headings.first?.id }
        .onDisappear { file.releaseMarkdown(consumer) }
    }

    private func moveSelection(by delta: Int) {
        guard !headings.isEmpty else { return }
        let position = headings.firstIndex { $0.id == selected } ?? (delta > 0 ? -1 : headings.count)
        selected = headings[min(max(0, position + delta), headings.count - 1)].id
    }
}

struct MarkdownMetadataView: View {
    let file: FileTab
    @State private var metadata: (properties: [MarkdownDocument.Property], warning: String?)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Front Matter", tableName: "Editor").font(.headline)
                if let metadata {
                    if let warning = metadata.warning {
                        Label(warning, systemImage: "exclamationmark.triangle")
                    } else if metadata.properties.isEmpty {
                        Text("No YAML metadata.", tableName: "Editor").foregroundStyle(.secondary)
                    }
                    ForEach(Array(metadata.properties.enumerated()), id: \.offset) { _, property in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: property.name).fontWeight(.medium)
                            Text(verbatim: property.value.isEmpty ? "—" : property.value)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding()
        }
        .frame(width: 300, height: 220)
        .task(id: file.textPreviewRequestID) {
            let request = file.textPreviewRequestID
            let result = await MarkdownDocument.metadata(file.text)
            guard !Task.isCancelled, request == file.textPreviewRequestID else { return }
            metadata = result
        }
    }
}

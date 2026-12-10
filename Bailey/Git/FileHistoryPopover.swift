import SwiftUI

struct FileHistoryRequest: Identifiable {
    let id = UUID()
    let path: String
    let context: PanelContext
    let connectionRevision: UInt64
    let anchor: Anchor

    enum Anchor: Equatable {
        case tab(UUID)
        case fileRow(String)
    }
}

extension EnvironmentValues {
    @Entry var fileHistoryOwner: WorkspaceWindowModel?
}

struct FileHistoryAnchor: ViewModifier {
    let anchor: FileHistoryRequest.Anchor?
    @Environment(\.fileHistoryOwner) private var manager

    private var presented: FileHistoryRequest? {
        guard let anchor, let request = manager?.fileHistoryRequest, request.anchor == anchor else { return nil }
        return request
    }

    func body(content: Content) -> some View {
        let id = presented?.id
        content.popover(item: Binding(get: { presented }, set: { value in
            if value == nil, let id, manager?.fileHistoryRequest?.id == id {
                manager?.fileHistoryRequest = nil
            }
        }), arrowEdge: .bottom) { request in
            if let manager {
                FileHistoryPopover(request: request, manager: manager)
                    .systemPresentationTypography()
                    .id(request.id)
            }
        }
        .onDisappear {
            if let id, manager?.fileHistoryRequest?.id == id { manager?.fileHistoryRequest = nil }
        }
    }
}

struct FileHistoryPopover: View {
    let request: FileHistoryRequest
    let manager: WorkspaceWindowModel
    @State private var target: GitFileHistory.Target?
    @State private var page: GitFileHistory.Page?
    @State private var failure: String?
    @State private var limit = 100
    @State private var displayedLimit = 0
    @State private var cursor = 0
    @FocusState private var focused: Bool

    private let rowHeight: CGFloat = 43

    var body: some View {
        let viewport = manager.attachedWindow?.contentLayoutRect.size
        let maxListHeight = OutlinePopoverLayout.heightLimit(for: viewport)
        VStack(alignment: .leading, spacing: 0) {
            if let page, !page.entries.isEmpty {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(page.entries.indices, id: \.self) { index in
                                row(page.entries[index], selected: index == cursor)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 6)
                    }
                    .frame(height: min(maxListHeight, rowHeight * CGFloat(page.entries.count) + 12))
                    .onChange(of: cursor) { _, value in
                        if page.entries.indices.contains(value) { scroll.scrollTo(page.entries[value].id) }
                    }
                }
                if page.hasMore {
                    HStack {
                        Button(String(localized: "Load More", table: "Git")) { limit += 100 }
                            .disabled(displayedLimit != limit)
                        if let failure {
                            Text(verbatim: failure).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        } else if displayedLimit != limit {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                }
            } else if let failure {
                Text(verbatim: failure).font(.caption).foregroundStyle(.secondary).padding(12)
            } else if page != nil {
                Text("No commits for this file", tableName: "Git")
                    .font(.caption).foregroundStyle(.secondary).padding(12)
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .accessibilityLabel(Text("File History", tableName: "Git"))
            }
        }
        .modifier(OutlinePopoverSurface(availableSize: viewport))
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.escape) {
            if manager.isCurrentFileHistory(request) { manager.fileHistoryRequest = nil }
            return .handled
        }
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.return) {
            guard let entries = page?.entries, entries.indices.contains(cursor) else { return .ignored }
            choose(entries[cursor])
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("File History", tableName: "Git"))
        .accessibilityIdentifier("bailey.file-history")
        .onChange(of: manager.isCurrentFileHistory(request)) { _, current in
            if !current, manager.fileHistoryRequest?.id == request.id { manager.fileHistoryRequest = nil }
        }
        .task(id: limit) {
            do {
                failure = nil
                let backend = request.context.backend
                let subject: GitFileHistory.Target?
                if let target { subject = target }
                else { subject = try await GitFileHistory.target(for: request.path, backend: backend) }
                let result: GitFileHistory.Page
                if let subject { result = try await GitFileHistory.page(for: subject, limit: limit, backend: backend) }
                else { result = .init(entries: [], hasMore: false) }
                guard !Task.isCancelled, manager.isCurrentFileHistory(request) else { return }
                target = subject
                page = result
                displayedLimit = limit
            } catch {
                guard !Task.isCancelled, manager.isCurrentFileHistory(request) else { return }
                failure = error.localizedDescription
            }
        }
    }

    private func row(_ entry: GitFileHistory.Entry, selected: Bool) -> some View {
        let date = entry.date.formatted(date: .abbreviated, time: .shortened)
        return Button { choose(entry) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.subject).lineLimit(1)
                HStack(spacing: 6) {
                    Text(verbatim: entry.author).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(verbatim: date).lineLimit(1).layoutPriority(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(selected ? OutlinePopoverLayout.selection : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .tooltip(entry.subject)
        .accessibilityLabel(Text(verbatim: entry.subject))
        .accessibilityValue(Text(verbatim: entry.author + ", " + date))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("bailey.file-history.entry")
        .id(entry.id)
    }

    private func choose(_ entry: GitFileHistory.Entry) {
        if let target { manager.openFileHistoryEntry(entry, root: target.root, request: request) }
    }

    private func move(_ by: Int) -> KeyPress.Result {
        guard let page, !page.entries.isEmpty else { return .ignored }
        cursor = max(0, min(page.entries.count - 1, cursor + by))
        return .handled
    }
}

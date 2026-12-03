import SwiftUI

/// The graph has one interactive hover card, not one timer and popover state per row.
@MainActor
@Observable
final class GitCommitHover {
    private(set) var visibleID: String?
    @ObservationIgnored private var hoveredID: String?
    @ObservationIgnored private var isInsideCard = false
    @ObservationIgnored private var isScrolling = false
    @ObservationIgnored private var reveal: Task<Void, Never>?
    @ObservationIgnored private var hide: Task<Void, Never>?

    func row(_ id: String, isInside: Bool) {
        if isInside {
            guard !isScrolling, hoveredID != id else { return }
            hoveredID = id
            reveal?.cancel()
            if visibleID == id {
                hide?.cancel()
            } else if !isInsideCard {
                scheduleHide()
                reveal = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, let self, hoveredID == id, !isInsideCard else { return }
                    visibleID = id
                }
            }
        } else if hoveredID == id {
            hoveredID = nil
            reveal?.cancel()
            if visibleID == id { scheduleHide() }
        }
    }

    func card(_ id: String, isInside: Bool) {
        guard visibleID == id else { return }
        isInsideCard = isInside
        if isInside {
            reveal?.cancel()
            hide?.cancel()
        } else {
            scheduleHide()
        }
    }

    func setScrolling(_ scrolling: Bool) {
        isScrolling = scrolling
        if scrolling { dismiss() }
    }

    func dismiss(_ id: String? = nil) {
        guard id == nil || visibleID == id else { return }
        reveal?.cancel()
        hide?.cancel()
        hoveredID = nil
        isInsideCard = false
        visibleID = nil
    }

    private func scheduleHide() {
        guard let id = visibleID, !isInsideCard, hoveredID != id else { return }
        hide?.cancel()
        hide = Task { [weak self] in
            // Allow crossing the native popover arrow before its content receives hover.
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self, visibleID == id, !isInsideCard, hoveredID != id else { return }
            visibleID = nil
        }
    }
}

struct GitCommitHoverCard<RemoteActions: View>: View {
    typealias Details = GitStatusModel.CommitHoverDetails

    let commit: GitStatusModel.RecentCommit
    let referenceColor: Color
    let addedColor: Color
    let deletedColor: Color
    let load: () async -> Details?
    let copyHash: () -> Void
    @ViewBuilder let remoteActions: () -> RemoteActions

    @State private var loaded = false
    @State private var details: Details?
    @State private var messageHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let date = details?.authoredAt ?? commit.date
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: commit.author).fontWeight(.semibold)
                Text(verbatim: "\(date.formatted(.relative(presentation: .named))) (\(date.formatted(date: .abbreviated, time: .shortened)))")
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 7)

            Text(verbatim: commit.subject)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.bottom, 8)

            if let body = details?.body, !body.isEmpty {
                ScrollView {
                    Text(verbatim: body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.bottom, 8)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                            messageHeight = $0
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(messageHeight, 25), 240))
            }
            Divider()
            HStack(spacing: 8) {
                if let changes = details?.changes {
                    Text("Changed files: \(changes.files)", tableName: "Git")
                    Text(verbatim: "+\(changes.insertions.formatted())")
                        .foregroundStyle(addedColor)
                        .accessibilityLabel(Text("\(changes.insertions) insertions", tableName: "Git"))
                    Text(verbatim: "−\(changes.deletions.formatted())")
                        .foregroundStyle(deletedColor)
                        .accessibilityLabel(Text("\(changes.deletions) deletions", tableName: "Git"))
                } else if !loaded {
                    ProgressView().controlSize(.small)
                    Text("Loading commit changes…", tableName: "Git").foregroundStyle(.secondary)
                } else {
                    Text("Unable to read commit details", tableName: "Git").foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            if !commit.references.isEmpty {
                Divider()
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(commit.references) { reference in
                            Label(reference.name, systemImage: reference.kind == .tag ? "tag.fill"
                                  : reference.kind == .detachedHead ? "circle" : "arrow.triangle.branch")
                                .lineLimit(1)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .foregroundStyle(referenceColor)
                                .background(referenceColor.opacity(0.13), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            Divider()
            HStack(spacing: 10) {
                Button(action: copyHash) {
                    Label(commit.shortHash, systemImage: "document.on.document")
                        .monospaced()
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .help(commit.hash)
                .accessibilityLabel(Text("Copy Commit Hash", tableName: "Git"))
                .accessibilityIdentifier("bailey.git.commitHover.copy")
                ScrollView(.horizontal) {
                    HStack(spacing: 10) { remoteActions() }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            }
            .foregroundStyle(.tint)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .font(.system(size: 13))
        .frame(width: 440, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bailey.git.commitHover")
        .task {
            let result = await load()
            guard !Task.isCancelled else { return }
            details = result
            loaded = true
        }
    }
}

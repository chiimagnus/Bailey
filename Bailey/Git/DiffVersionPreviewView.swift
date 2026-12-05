import SwiftUI

/// The comparison has one presentation owner. Each visible column uses the ordinary file renderer.
struct DiffVersionPreviewView: View {
    let diff: DiffTab
    let isFocused: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if !diff.source.isPlainRevision {
                VersionSide(diff: diff, before: true, isFocused: isFocused, canFocus: canFocus, onFocused: onFocused)
                Divider()
            }
            VersionSide(diff: diff, before: false, isFocused: isFocused, canFocus: canFocus, onFocused: onFocused)
        }
    }

    private struct VersionSide: View {
        let diff: DiffTab
        let before: Bool
        let isFocused: Bool
        let canFocus: () -> Bool
        let onFocused: () -> Void
        @State private var result: DiffTab.VersionPreview?

        private var title: String {
            if before { return String(localized: "Before", table: "Git") }
            if diff.source.isPlainRevision { return diff.title }
            if diff.source.hasWorktreeAfter {
                return String(localized: "Saved Worktree", table: "Git")
            }
            return String(localized: "After", table: "Git")
        }

        var body: some View {
            Group {
                switch result {
                case .file(let file):
                    FileViewerView(file: file, isFocused: isFocused, canFocus: canFocus,
                                   onFocused: {
                                       diff.focusedVersionFile = file
                                       onFocused()
                                   }, rendersOnlyPreview: true,
                                   onRevealFileSource: { diff.showsVersionPreview = false })
                        .id(file.id)
                case .missing:
                    ContentUnavailableView(String(localized: "File not present in this version", table: "Git"),
                                           systemImage: "doc")
                case .failed(let message):
                    ContentUnavailableView {
                        Label(String(localized: "Preview Unavailable", table: "Git"),
                              systemImage: "exclamationmark.triangle")
                    } description: { Text(message) }
                case nil: ProgressView().controlSize(.small)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                    .padding(4)
                    .allowsHitTesting(false)
            }
            .task(id: diff.versionPreviewRevision) {
                let preview = try? await diff.readVersionPreview(before: before)
                guard !Task.isCancelled, let preview else {
                    preview?.retire()
                    return
                }
                releasePreview()
                result = preview
            }
            .onDisappear(perform: releasePreview)
        }

        private func releasePreview() {
            if case .file(let file) = result, diff.focusedVersionFile === file {
                diff.focusedVersionFile = nil
            }
            result?.retire()
            result = nil
        }
    }
}

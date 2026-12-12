import SwiftUI

/// The comparison has one presentation owner. Each visible column uses the ordinary file renderer.
struct DiffVersionPreviewView: View {
    let diff: DiffTab
    let isFocused: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void
    var presentationWindow: () -> NSWindow? = { nil }
    var onMarkdownLink: (FileTab, MarkdownNavigation) async -> Bool = { _, _ in false }

    var body: some View {
        HStack(spacing: 0) {
            if !diff.source.isPlainRevision {
                VersionSide(diff: diff, before: true, isFocused: isFocused, canFocus: canFocus,
                            onFocused: onFocused, presentationWindow: presentationWindow, onMarkdownLink: onMarkdownLink)
                Divider()
            }
            VersionSide(diff: diff, before: false, isFocused: isFocused, canFocus: canFocus,
                        onFocused: onFocused, presentationWindow: presentationWindow, onMarkdownLink: onMarkdownLink)
        }
    }

    private struct VersionSide: View {
        let diff: DiffTab
        let before: Bool
        let isFocused: Bool
        let canFocus: () -> Bool
        let onFocused: () -> Void
        let presentationWindow: () -> NSWindow?
        let onMarkdownLink: (FileTab, MarkdownNavigation) async -> Bool
        @State private var pdfPaneHost = PDFPaneHost()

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
                switch diff.presentedVersionPreview(before: before) {
                case .file(let file):
                    FileViewerView(file: file,
                                   isFocused: isFocused && (file.isMediaFile || diff.focusedVersionFile === file),
                                   canFocus: canFocus,
                                   onFocused: {
                                       if diff.focusVersionFile(file, before: before) { onFocused() }
                                   }, presentationWindow: presentationWindow,
                                   rendersOnlyPreview: file.canPreviewFile || !isText(file), pdfPaneHost: pdfPaneHost,
                                   onMarkdownLink: { await onMarkdownLink(file, $0) },
                                   onPDFLink: { url in Task { _ = await onMarkdownLink(file, .reader(url)) } },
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
                    .workspaceFloatingSurface(cornerRadius: 4)
                    .padding(4)
                    .allowsHitTesting(false)
            }
            .task(id: diff.versionPreviewRevision) {
                await diff.prepareVersionPreview(before: before)
            }
        }

        private func isText(_ file: FileTab) -> Bool {
            if case .text = file.content { return true }
            return false
        }

    }
}

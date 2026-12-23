import SwiftUI
import UniformTypeIdentifiers

struct PanelContentView: View {
    private let themeChanges = Theme.changes
    let tab: PaneTab
    var isFocused: Bool
    var canFocus: () -> Bool = { true }
    var isDisplayed: () -> Bool = { true }
    var onFocused: () -> Void
    var onNewBrowserTab: (String?) -> Void
    var onNewFileTab: (String) -> Void
    var presentationWindow: () -> NSWindow? = { nil }
    var resourceDirectory: String?
    var rendersOnlyPreview = false
    var pdfPaneHost = PDFPaneHost()
    var onMarkdownLink: (FileTab, MarkdownNavigation) async -> Bool = { _, _ in false }
    var onPDFLink: (FileTab, URL) -> Void = { _, _ in }
    var onRevealFileSource: () -> Void = {}
    var onFileHistory: ((FileTab) -> Void)?
    var onDiffHunk: ((GitDiffHunk.Request) -> Void)?
    var onExternalFilesDropped: ([NSItemProvider]) -> Bool = { _ in false }

    var body: some View {
        let _ = themeChanges.revision
        Group {
            switch tab.content {
            case .blank:
                Color.clear
                    .contentShape(Rectangle())
                    .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil, perform: onExternalFilesDropped)
            case .session(let session):
                TerminalHostView(
                    session: session,
                    isFocused: isFocused,
                    canFocus: canFocus,
                    onFocused: onFocused,
                    onNewBrowserTab: onNewBrowserTab,
                    onNewFileTab: onNewFileTab
                )
                .linkHoverStatus()
                .overlay(alignment: .topTrailing) {
                    if session.find.isPresented {
                        TerminalFindBar(find: session.find)
                    }
                }
            case .file(let file):
                FileViewerView(
                    file: file, isFocused: isFocused, canFocus: canFocus, onFocused: onFocused,
                    presentationWindow: presentationWindow,
                    resourceDirectory: resourceDirectory,
                    rendersOnlyPreview: rendersOnlyPreview, pdfPaneHost: pdfPaneHost,
                    onMarkdownLink: { [weak file, onMarkdownLink] url in
                        guard let file else { return false }
                        return await onMarkdownLink(file, url)
                    },
                    onPDFLink: { [weak file, onPDFLink] url in
                        if let file { onPDFLink(file, url) }
                    },
                    onRevealFileSource: onRevealFileSource,
                    onFileHistory: onFileHistory.map { action in
                        { [weak file] in if let file { action(file) } }
                    }
                )
                .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil, perform: onExternalFilesDropped)
            case .browser(let browser):
                BrowserView(
                    browser: browser,
                    isFocused: isFocused,
                    canFocus: canFocus,
                    onFocused: onFocused,
                    onNewBrowserTab: onNewBrowserTab,
                    isDisplayed: isDisplayed,
                    onExternalFilesDropped: onExternalFilesDropped
                )
            case .diff(let diff):
                DiffViewerView(diff: diff, isSelected: true, isFocused: isFocused,
                               canFocus: canFocus, onFocused: onFocused, onHunk: onDiffHunk,
                               presentationWindow: presentationWindow, onMarkdownLink: onMarkdownLink)
                    .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil, perform: onExternalFilesDropped)
            }
        }
    }
}

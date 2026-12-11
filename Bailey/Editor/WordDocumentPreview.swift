import AppKit
import Observation
import SwiftUI
import WebKit

@MainActor
@Observable
final class WordDocumentPreview: NSObject, WKNavigationDelegate {
    let container = DocumentSurface()
    private(set) var error: String?
    private(set) var limitation: String?
    private(set) var isReady = false
    @ObservationIgnored private var data: Data?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var keepLight = false

    init(data: Data) { self.data = data }

    func prepare() {
        guard !retired, preparation == nil, let data else { return }
        preparation = Task { [weak self] in
            do {
                let html = try await Self.page(data)
                guard !Task.isCancelled, let self, !self.retired else { return }
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
                let bridge = WordPreviewBridge()
                bridge.preview = self
                configuration.userContentController.add(bridge, name: "wordState")
                let web = WKWebView(frame: .zero, configuration: configuration)
                web.allowsLinkPreview = false
                web.navigationDelegate = self
                web.setAccessibilityIdentifier("bailey.word.preview")
                self.webView = web
                self.container.install(web)
                web.loadHTMLString(html, baseURL: nil)
                self.deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(30)) }
                    catch { return }
                    self?.fail()
                }
            } catch is CancellationError {
                return
            } catch {
                self?.fail()
            }
        }
    }

    isolated deinit { retire() }

    func retire() {
        guard !retired else { return }
        retired = true
        preparation?.cancel()
        preparation = nil
        deadline?.cancel()
        deadline = nil
        data = nil
        isReady = false
        unload()
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard !retired, message.webView === webView, message.frameInfo.isMainFrame,
              let state = message.body as? [String: Any] else { return }
        guard state["ready"] as? Bool == true else { fail(); return }
        deadline?.cancel()
        deadline = nil
        isReady = true
        applyCanvasAppearance()
        var notes: [String] = []
        if state["groups"] as? Bool == true {
            notes.append(String(localized: "Some grouped drawings may be incomplete.", table: "WordPreview"))
        }
        if state["missingContent"] as? Bool == true {
            notes.append(String(localized: "Some embedded content could not be displayed.", table: "WordPreview"))
        }
        limitation = notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    func setLightPreview(_ enabled: Bool) {
        guard keepLight != enabled else { return }
        keepLight = enabled
        applyCanvasAppearance()
    }

    private func applyCanvasAppearance() {
        guard let web = webView else { return }
        PreviewAppearance.apply(to: web, keepLight: keepLight)
        web.underPageBackgroundColor = keepLight ? .white : nil
        guard isReady else { return }
        // This attribute controls only the generated reader's surrounding canvas.
        // The document's own page backgrounds and formatting are unchanged.
        web.evaluateJavaScript("document.documentElement.toggleAttribute('data-bailey-light', \(keepLight))",
                               completionHandler: nil)
    }

    private func fail() {
        guard !retired else { return }
        deadline?.cancel()
        deadline = nil
        isReady = false
        error = String(localized: "Could not preview this Word document.", table: "WordPreview")
        unload()
    }

    private func unload() {
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "wordState")
        webView?.navigationDelegate = nil
        webView?.loadHTMLString("", baseURL: nil)
        container.install(nil)
        webView = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !retired, let url = navigationAction.request.url else { return .cancel }
        return url.absoluteString == "about:blank" || url.absoluteString.hasPrefix("about:blank#") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { fail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { fail() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

    @concurrent private static func page(_ data: Data) async throws -> String {
        let nonce = UUID().uuidString
        let policy = "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; "
            + "img-src data: blob:; font-src data: blob:; connect-src 'none'; frame-src 'none'; "
            + "object-src 'none'; base-uri 'none'; form-action 'none'"
        var html = "<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
        html += "<meta name=\"color-scheme\" content=\"light\"><style>body{margin:0} .docx-wrapper{padding:16px}"
            + ":root[data-bailey-light] .docx-wrapper{background:white!important}</style>"
        for name in ["word-jszip.min", "word-docx-preview", "word-reader"] {
            try Task.checkCancellation()
            guard let url = Bundle.main.url(forResource: name, withExtension: "js") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let script = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
            html += "<script nonce=\"\(nonce)\">\(script)</script>"
        }
        try Task.checkCancellation()
        html += "<main id=\"word-document\"></main><script nonce=\"\(nonce)\">baileyReadWord('\(data.base64EncodedString())')</script>"
        return html
    }
}

private final class WordPreviewBridge: NSObject, WKScriptMessageHandler {
    weak var preview: WordDocumentPreview?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        preview?.receive(message)
    }
}

struct WordDocumentView: View {
    let preview: WordDocumentPreview
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let onOpenExternal: () -> Void
    @Environment(\.previewKeepsLight) private var keepLight

    var body: some View {
        VStack(spacing: 0) {
            if let limitation = preview.limitation {
                Text(limitation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            NativeDocumentSurface(surface: preview.container, canFocus: canFocus, onFocused: onFocused)
        }
        .overlay {
            if let error = preview.error {
                ContentUnavailableView {
                    Label(error, systemImage: "doc.text")
                } actions: {
                    Button(String(localized: "Open in Another Application", table: "Editor"), action: onOpenExternal)
                }
            } else if !preview.isReady {
                ProgressView().controlSize(.small)
            }
        }
        .onChange(of: keepLight, initial: true) { _, enabled in preview.setLightPreview(enabled) }
        .onAppear { preview.prepare() }
    }
}

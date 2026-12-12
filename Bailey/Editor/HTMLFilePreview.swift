import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct HTMLFilePreview: View {
    let file: FileTab
    let directory: String?
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let openLink: (MarkdownNavigation) async -> Bool
    let onShowSource: () -> Void

    var body: some View {
        let request = file.textPreviewRequestID
        let scope = file.previewResource(in: directory)
        Group {
            if let preview = file.htmlPreview {
                if preview.failed {
                    ContentUnavailableView {
                        Label(String(localized: "HTML Preview Unavailable", table: "Editor"),
                              systemImage: "doc.text.magnifyingglass")
                    } actions: {
                        Button(String(localized: "Show Source", table: "Editor"), action: onShowSource)
                    }
                } else {
                    BrowserPageSurface(
                        webView: preview.webView, isRetired: { preview.isRetired },
                        onFocused: onFocused, onDetach: preview.suspend
                    )
                    .linkHoverStatus()
                    .overlay(alignment: .topTrailing) {
                        if preview.showsFind {
                            HTMLPreviewFindBar(preview: preview, canFocus: canFocus, onFocused: onFocused)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: [request, scope.directory ?? "", String(file.previewAssetRevision)]) {
            await file.showHTMLPreview(request: request, in: directory, openLink: openLink)
        }
    }
}

private struct HTMLPreviewFindBar: View {
    @Bindable var preview: HTMLPreview
    let canFocus: () -> Bool
    let onFocused: () -> Void

    var body: some View {
        FindWidget(query: $preview.findQuery,
                   count: preview.findMatchFound == false ? String(localized: "No matches", table: "Interface") : "",
                   hasMatches: !preview.findQuery.isEmpty && preview.findMatchFound != false,
                   noResults: preview.findMatchFound == false,
                   focusRequest: preview.findFocusRequest,
                   canFocus: { preview.showsFind && canFocus() && preview.webView.window?.isKeyWindow == true }, onFocused: onFocused,
                   navigate: preview.navigateFind,
                   dismiss: preview.dismissFind,
                   restoreFocus: {
                       DispatchQueue.main.async {
                           guard !preview.showsFind, canFocus(), NSApp.isActive,
                                 let window = preview.webView.window, window.isKeyWindow else { return }
                           window.makeFirstResponder(preview.webView)
                       }
                   },
                   options: { EmptyView() }, replacement: { _, _ in EmptyView() })
    }
}

private final class HTMLPageLinkBridge: NSObject, WKScriptMessageHandler {
    weak var preview: HTMLPreview?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let source = message.frameInfo.request.url,
              let href = message.body as? String, let url = URL(string: href) else { return }
        preview?.followLink(url, from: source)
    }
}

@Observable
final class HTMLPreview: NSObject, WKNavigationDelegate {
    private struct Revision: Equatable {
        let target: String
        let document: String
        let directory: String?
        let assets: UInt

        func sharesReadingPosition(with other: Revision) -> Bool {
            target == other.target && directory == other.directory
        }
    }

    let webView: BrowserWebView
    @ObservationIgnored private(set) var isRetired = false
    private(set) var failed = false
    private(set) var showsFind = false
    private(set) var findFocusRequest = 0
    private(set) var findMatchFound: Bool?
    var findQuery = "" {
        didSet {
            guard !isRetired, findQuery != oldValue else { return }
            invalidateFind()
            if showsFind, !findQuery.isEmpty { enqueueFind(.match(findQuery, backwards: false)) }
        }
    }

    private enum FindRequest {
        case match(String, backwards: Bool)
        case selection(restart: Bool)
    }

    @ObservationIgnored private var findGeneration: UInt = 0
    @ObservationIgnored private var findTask: Task<Void, Never>?
    @ObservationIgnored private let handler = HTMLPreviewScheme()
    @ObservationIgnored var openLink: ((MarkdownNavigation) async -> Bool)?
    @ObservationIgnored var hoverWorkspace: String?
    @ObservationIgnored var allowsCrossDocumentLinks = true
    @ObservationIgnored private var pendingFragment: String?
    @ObservationIgnored private var revision: Revision?
    @ObservationIgnored private var navigation: WKNavigation?
    @ObservationIgnored private var nextNavigationURL: URL?
    @ObservationIgnored private var attempt: UInt = 0
    @ObservationIgnored private var scrollToRestore: CGPoint?
    @ObservationIgnored private var installedContentRules = false

    var hasRefreshableAssets: Bool { !failed && handler.hasRequestedAssets }
    var mountedAssetDirectory: String? {
        webView.superview != nil && hasRefreshableAssets ? handler.assetDirectory : nil
    }

    private static let contentRules = Task { @MainActor in
        try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "bailey-static-file-preview-v1", encodedContentRuleList: #"""
            [
              {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^bailey-preview://"},"action":{"type":"ignore-previous-rules"}}
            ]
            """#
        )
    }

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(handler, forURLScheme: HTMLPreviewScheme.scheme)
        let bridge = HTMLPageLinkBridge()
        configuration.userContentController.add(bridge, contentWorld: .defaultClient, name: "baileyHTMLLink")
        configuration.userContentController.addUserScript(WKUserScript(source: """
            document.addEventListener('click', event => {
                const link = event.target?.closest?.('a[href], area[href]');
                if (!event.isTrusted || event.defaultPrevented || !link || link.hasAttribute('download')) return;
                const href = link.getAttribute('href');
                if (!URL.canParse(href, document.baseURI)) return;
                const url = new URL(href, document.baseURI);
                const page = new URL(document.URL);
                if (url.protocol === page.protocol && url.host === page.host &&
                    url.pathname === page.pathname && url.search === page.search && href.includes('#')) return;
                event.preventDefault();
                window.webkit.messageHandlers.baileyHTMLLink.postMessage(url.href);
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        webView = BrowserWebView(frame: .zero, configuration: configuration)
        webView.usesReadOnlyContextMenu = true
        super.init()
        bridge.preview = self
        webView.navigationDelegate = self
        webView.linkHoverDestination = { [weak self] url in self?.hoverDestination(url) }
    }

    func hoverDestination(_ url: URL) -> String? {
        guard !isRetired, handler.enabled else { return nil }
        if handler.matchesDocument(url), let fragment = url.fragment { return "#" + fragment }
        guard allowsCrossDocumentLinks, openLink != nil else { return nil }
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host == nil ? nil : url.absoluteString
        case HTMLPreviewScheme.scheme:
            guard let path = handler.scopedPath(for: url) else { return nil }
            let value = path + (url.fragment.map { "#" + $0 } ?? "")
            return hoverWorkspace.map { $0 + ": " + value } ?? value
        default: return nil
        }
    }

    func display(_ text: String, resource: PreviewResource, target: String,
                 request: String, assets: UInt, isCurrent: () -> Bool) async {
        guard !isRetired, !Task.isCancelled, isCurrent() else { return }
        let revision = Revision(target: target, document: request, directory: resource.directory, assets: assets)
        if self.revision == revision, navigation != nil, !failed {
            handler.enabled = true
            return
        }
        let sameTarget = self.revision?.sharesReadingPosition(with: revision) == true
        let editing = sameTarget && self.revision?.document != request
        if sameTarget, !editing, navigation != nil, !failed {
            let liveAttempt = attempt
            let changed = await handler.assetsChanged(in: resource)
            guard !Task.isCancelled, self.attempt == liveAttempt, isCurrent() else { return }
            if !changed {
                self.revision = revision
                handler.enabled = true
                return
            }
        }
        let pendingScroll = sameTarget ? scrollToRestore : nil
        invalidate()
        self.revision = revision
        scrollToRestore = pendingScroll
        let attempt = self.attempt
        do {
            if editing { try await Task.sleep(for: .milliseconds(120)) }
            guard let rules = try await Self.contentRules.value else { throw URLError(.cannotLoadFromNetwork) }
            let data = try await Self.documentBytes(text)
            try Task.checkCancellation()
            guard self.attempt == attempt, isCurrent() else { return }
            // The old page stays readable while edits coalesce. Sample it only
            // when we are ready to navigate, unless a navigation already owns the anchor.
            if sameTarget, scrollToRestore == nil {
                let offsets = try? await webView.evaluateJavaScript("([window.scrollX, window.scrollY])",
                                                                   contentWorld: .defaultClient) as? [Double]
                guard !Task.isCancelled, self.attempt == attempt, isCurrent() else { return }
                if let offsets, offsets.count == 2, offsets.allSatisfy(\.isFinite) {
                    scrollToRestore = CGPoint(x: offsets[0], y: offsets[1])
                }
            }
            let url = try handler.install(document: data, resource: resource)
            if !installedContentRules {
                webView.configuration.userContentController.add(rules)
                installedContentRules = true
            }
            failed = false
            nextNavigationURL = url
            navigation = webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            if navigation == nil { failed = true }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, self.attempt == attempt, isCurrent() { failed = true }
        }
    }

    @concurrent private static func documentBytes(_ text: String) async throws -> Data {
        try Task.checkCancellation()
        guard text.utf8.count <= FileTab.maxTextBytes else { throw WorkspaceError.tooLarge }
        return Data(text.utf8)
    }

    fileprivate func followLink(_ url: URL, from source: URL) {
        guard !isRetired, handler.enabled, handler.matchesDocument(source),
              webView.window != nil, openLink != nil else { return }
        let action: MarkdownNavigation
        switch url.scheme?.lowercased() {
        case "http", "https":
            guard url.host != nil else { return }
            action = .reader(url)
        case HTMLPreviewScheme.scheme:
            guard let path = handler.scopedPath(for: url) else { return }
            action = .htmlPath(path, fragment: URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment)
        default: return
        }
        let generation = attempt
        Task { [weak self] in
            guard let self, attempt == generation, handler.enabled, webView.window != nil else { return }
            _ = await openLink?(action)
        }
    }

    func revealFragment(_ fragment: String) {
        pendingFragment = fragment
        if navigation != nil, !webView.isLoading { scrollToPendingFragment() }
    }

    private func scrollToPendingFragment() {
        guard let fragment = pendingFragment, let url = handler.documentURL else { return }
        pendingFragment = nil
        webView.callAsyncJavaScript(
            """
            if (location.href.split('#')[0] !== expected) return;
            location.hash = fragment ? '#' + encodeURIComponent(fragment) : '';
            if (!fragment) window.scrollTo(0, 0);
            """, arguments: ["expected": url.absoluteString, "fragment": fragment], in: nil, in: .defaultClient
        ) { _ in }
    }

    func presentFind() {
        guard !isRetired, !failed, webView.window != nil else { return }
        let wasPresented = showsFind
        let responder = webView.window?.firstResponder as? NSView
        showsFind = true
        if !wasPresented || responder?.isDescendant(of: webView) == true {
            enqueueFind(.selection(restart: !wasPresented))
        }
        findFocusRequest &+= 1
    }

    func dismissFind() {
        showsFind = false
        invalidateFind()
    }

    func navigateFind(forward: Bool) {
        guard showsFind, !findQuery.isEmpty else { return }
        enqueueFind(.match(findQuery, backwards: !forward))
    }

    /// WebKit changes its own page selection while finding. Serialize its
    /// operations, and discard superseded queries and retired page results.
    private func enqueueFind(_ request: FindRequest) {
        let previous = findTask
        let generation = findGeneration
        findTask = Task { [weak self] in
            await previous?.value
            guard let self, !isRetired, !Task.isCancelled, findGeneration == generation,
                  !failed, webView.window != nil else { return }
            switch request {
            case .match(let query, let backwards):
                let configuration = WKFindConfiguration()
                configuration.backwards = backwards
                configuration.wraps = true
                let found = try? await webView.find(query, configuration: configuration).matchFound
                guard !Task.isCancelled, findGeneration == generation else { return }
                if found == true {
                    // WebKit's native Find selects its result in the page. Keep
                    // its range in the isolated client world, not in the document.
                    _ = try? await webView.evaluateJavaScript("""
                        (() => {
                            const selection = window.getSelection();
                            window.baileyFindMatchRange = selection?.rangeCount ? selection.getRangeAt(0).cloneRange() : null;
                        })()
                        """, contentWorld: .defaultClient)
                }
                guard !Task.isCancelled, findGeneration == generation else { return }
                findMatchFound = found
            case .selection(let restart):
                let selected = try? await webView.evaluateJavaScript("""
                    (() => {
                        const selection = window.getSelection();
                        if (!selection?.rangeCount || selection.isCollapsed) return '';
                        const range = selection.getRangeAt(0);
                        const match = window.baileyFindMatchRange;
                        if (match && range.startContainer === match.startContainer &&
                            range.startOffset === match.startOffset && range.endContainer === match.endContainer &&
                            range.endOffset === match.endOffset) return '';
                        return selection.toString();
                    })()
                    """, contentWorld: .defaultClient) as? String
                guard !Task.isCancelled, findGeneration == generation, showsFind else { return }
                guard let selected, !selected.isEmpty, selected.utf16.count < 524_288,
                      !selected.contains(where: \.isNewline) else {
                    if restart, !findQuery.isEmpty { enqueueFind(.match(findQuery, backwards: false)) }
                    return
                }
                if findQuery == selected { findMatchFound = true }
                else { findQuery = selected }
            }
        }
    }

    private func invalidateFind() {
        findGeneration &+= 1
        findTask?.cancel()
        findMatchFound = nil
    }

    func suspend() {
        guard !isRetired else { return }
        showsFind = false
        openLink = nil
        if webView.isLoading || handler.isLoading || navigation == nil {
            let previous = revision
            let scroll = scrollToRestore
            invalidate()
            revision = previous
            scrollToRestore = scroll
        } else {
            invalidateFind()
            handler.enabled = false
        }
    }

    func retire() {
        guard !isRetired else { return }
        isRetired = true
        let hadPage = navigation != nil || webView.url != nil
        showsFind = false
        findQuery = ""
        openLink = nil
        pendingFragment = nil
        webView.navigationDelegate = nil
        webView.clearSurfaceCallbacks()
        invalidate()
        findTask = nil
        webView.removeFromSuperview()
        // AppKit can still retain the native view after the tab chooses to close.
        // Stopping resource loads does not unload its already committed document.
        if hadPage { webView.loadHTMLString("", baseURL: nil) }
    }

    func invalidate() {
        webView.linkHoverStatus?.clear(from: webView)
        invalidateFind()
        attempt &+= 1
        revision = nil
        navigation = nil
        scrollToRestore = nil
        nextNavigationURL = nil
        webView.stopLoading()
        handler.invalidate()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
        -> WKNavigationActionPolicy {
        if let url = action.request.url, url.fragment != nil,
           action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload,
           handler.matchesDocument(url) { return .allow }
        guard let url = nextNavigationURL, action.request.url == url,
              action.navigationType == .other, action.targetFrame?.isMainFrame == true,
              !action.shouldPerformDownload else {
            return .cancel
        }
        nextNavigationURL = nil
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async
        -> WKNavigationResponsePolicy {
        guard response.isForMainFrame, response.response.url == handler.documentURL,
              response.response.mimeType == "text/html", response.canShowMIMEType else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didFail code: WKNavigation!, withError error: any Error) {
        if let navigation, code === navigation { failed = true }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation code: WKNavigation!, withError error: any Error) {
        if let navigation, code === navigation { failed = true }
    }

    func webView(_ webView: WKWebView, didFinish code: WKNavigation!) {
        guard let navigation, code === navigation else { return }
        if showsFind, !findQuery.isEmpty { enqueueFind(.match(findQuery, backwards: false)) }
        if pendingFragment != nil {
            scrollToRestore = nil
            scrollToPendingFragment()
            return
        }
        guard let scroll = scrollToRestore, let url = handler.documentURL else { return }
        let generation = attempt
        webView.callAsyncJavaScript(
            "if (location.href === expected) window.scrollTo({left, top, behavior: 'instant'});",
            arguments: ["expected": url.absoluteString, "left": scroll.x, "top": scroll.y],
            in: nil, in: .defaultClient
        ) { [weak self] _ in
            guard let self, self.attempt == generation else { return }
            self.scrollToRestore = nil
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isRetired else { return }
        invalidate()
        failed = true
    }
}

private final class HTMLPreviewScheme: NSObject, WKURLSchemeHandler {
    static let scheme = "bailey-preview"
    private static let policy = [
        "default-src 'none'",
        "script-src \(scheme): 'unsafe-inline'",
        "connect-src \(scheme):",
        "style-src \(scheme): 'unsafe-inline'",
        "img-src \(scheme):",
        "font-src \(scheme):",
        "base-uri 'none'",
        "form-action 'none'",
        "frame-ancestors 'none'",
        "sandbox allow-same-origin allow-scripts",
    ].joined(separator: "; ")
    private static let concurrentReads = 4
    private static let resourceLimit = 128
    private static let byteLimit = FileTab.maxTextBytes

    private(set) var documentURL: URL?
    private var document: Data?
    private var resource: PreviewResource?
    private var pending: [(any WKURLSchemeTask, String, HTMLPreviewAsset)] = []
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var callbacks: [ObjectIdentifier: any WKURLSchemeTask] = [:]
    private struct ObservedAsset {
        let asset: HTMLPreviewAsset
        let version: PreviewResource.AssetVersion?
    }
    private var observed: [String: ObservedAsset] = [:]
    private var remainingReads = 0
    private var remainingBytes = 0
    private var remainingRasterPixels = 0
    var enabled = false
    var isLoading: Bool { !pending.isEmpty || !callbacks.isEmpty }
    var hasRequestedAssets: Bool { documentURL != nil && remainingReads < Self.resourceLimit }
    var assetDirectory: String? { resource?.directory }

    /// Check only paths that the displayed document has actually requested.
    /// A refresh alone does not navigate or change the live WebKit document.
    func assetsChanged(in resource: PreviewResource) async -> Bool {
        let assets = observed.sorted {
            if ($0.value.version != nil) != ($1.value.version != nil) { return $0.value.version != nil }
            return $0.key < $1.key
        }
        var budget = Self.byteLimit
        for (path, observed) in assets {
            guard !Task.isCancelled, budget > 0 else { return false }
            do {
                let update = try await resource.revalidate(path: path, maxBytes: min(budget, observed.asset.byteLimit),
                                                           previous: observed.version)
                budget -= update.version.bytes.byteCount
                guard let replacement = update.replacement else { continue }
                if observed.version != nil { return true }
                // A broken/missing resource only changes the rendered page if
                // the replacement can now be served by the same scheme.
                _ = try await observed.asset.payload(replacement, version: update.version)
                return true
            } catch WorkspaceError.timedOut, RemoteConnectionError.notConnected {
                return false
            } catch WorkspaceError.changedExternally {
                continue
            } catch {
                if !Task.isCancelled, observed.version != nil { return true }
            }
        }
        return false
    }

    func install(document: Data, resource: PreviewResource) throws -> URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = UUID().uuidString.lowercased()
        if let directory = resource.directory, LocalPathScope.contains(resource.path, in: directory) {
            // The WebKit origin represents the authorized directory, not the filesystem root.
            let prefixLength = directory.hasSuffix("/") ? directory.count - 1 : directory.count
            components.path = "/" + resource.path.dropFirst(prefixLength).drop(while: { $0 == "/" })
        } else {
            components.path = resource.path
        }
        guard let url = components.url else { throw URLError(.badURL) }
        documentURL = url
        self.document = document
        self.resource = resource
        remainingReads = Self.resourceLimit
        remainingBytes = Self.byteLimit
        remainingRasterPixels = RasterPreview.pixelLimit
        enabled = true
        return url
    }

    func invalidate() {
        enabled = false
        documentURL = nil
        document = nil
        resource = nil
        observed.removeAll()
        let stopped = pending.map(\.0) + Array(callbacks.values)
        pending.removeAll()
        callbacks.removeAll()
        for task in running.values { task.cancel() }
        for callback in stopped { callback.didFailWithError(URLError(.cancelled)) }
    }

    func matchesDocument(_ url: URL) -> Bool {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return documentURL != nil && components?.url == documentURL
    }

    func scopedPath(for url: URL) -> String? {
        guard let directory = resource?.directory,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == Self.scheme, components.host == documentURL?.host,
              components.port == nil, components.user == nil, components.password == nil,
              components.path.hasPrefix("/") else { return nil }
        return (directory.hasSuffix("/") ? String(directory.dropLast()) : directory) + components.path
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard enabled, let url = task.request.url, task.request.httpMethod == "GET",
              url.scheme == Self.scheme, url.host == documentURL?.host, url.port == nil,
              url.user == nil, url.password == nil else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        if url == documentURL, let document {
            self.document = nil
            respond(to: task, at: url, data: document, type: "text/html; charset=UTF-8")
            return
        }
        guard remainingReads > 0, remainingBytes > 0, url != documentURL,
              let candidate = scopedPath(for: url), let asset = HTMLPreviewAsset(path: candidate) else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        remainingReads -= 1
        pending.append((task, candidate, asset))
        startReads()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        pending.removeAll { ObjectIdentifier($0.0) == id }
        callbacks.removeValue(forKey: id)
        running[id]?.cancel()
    }

    private func startReads() {
        while enabled, running.count < Self.concurrentReads, !pending.isEmpty, let resource {
            let (callback, path, asset) = pending.removeFirst()
            guard let url = callback.request.url, remainingBytes > 0 else {
                callback.didFailWithError(URLError(.resourceUnavailable))
                continue
            }
            let id = ObjectIdentifier(callback)
            callbacks[id] = callback
            let limit = min(remainingBytes, asset.byteLimit)
            running[id] = Task { [weak self] in
                let result: Result<HTMLPreviewAsset.Payload, any Error>
                do { result = .success(try await asset.read(from: resource, path: path, limit: limit)) }
                catch { result = .failure(error) }
                self?.complete(ObjectIdentifier(callback), at: url, path: path, asset: asset, with: result)
            }
        }
    }

    private func complete(
        _ id: ObjectIdentifier, at url: URL, path: String, asset: HTMLPreviewAsset,
        with result: Result<HTMLPreviewAsset.Payload, any Error>
    ) {
        running.removeValue(forKey: id)
        defer { startReads() }
        guard let callback = callbacks.removeValue(forKey: id) else { return }
        switch result {
        case .success(let payload) where payload.byteCost <= remainingBytes && payload.rasterPixels <= remainingRasterPixels:
            remainingBytes -= payload.byteCost
            remainingRasterPixels -= payload.rasterPixels
            observed[path] = ObservedAsset(asset: asset, version: payload.version)
            respond(to: callback, at: url, data: payload.data, type: asset.contentType)
        case .success:
            callback.didFailWithError(WorkspaceError.tooLarge)
        case .failure(let error):
            if observed[path] == nil { observed[path] = ObservedAsset(asset: asset, version: nil) }
            callback.didFailWithError(error)
        }
    }

    private func respond(to task: any WKURLSchemeTask, at url: URL, data: Data, type: String) {
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": type,
            "Content-Length": String(data.count),
            "Content-Security-Policy": Self.policy,
            "X-Content-Type-Options": "nosniff",
            "X-DNS-Prefetch-Control": "off",
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
        ]) else { return task.didFailWithError(URLError(.badServerResponse)) }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
}

private nonisolated enum HTMLPreviewAsset {
    case style, script, json, svg, raster(String), font(String, [UInt8])

    struct Payload: Sendable {
        let data: Data
        let byteCost: Int
        let rasterPixels: Int
        let version: PreviewResource.AssetVersion
    }

    init?(path: String) {
        switch (path as NSString).pathExtension.lowercased() {
        case "css": self = .style
        case "js", "mjs": self = .script
        case "json": self = .json
        case "svg": self = .svg
        case "png": self = .raster("png")
        case "jpeg", "jpg": self = .raster("jpeg")
        case "gif": self = .raster("gif")
        case "webp": self = .raster("webp")
        case "woff": self = .font("woff", Array("wOFF".utf8))
        case "woff2": self = .font("woff2", Array("wOF2".utf8))
        case "ttf": self = .font("ttf", [0, 1, 0, 0])
        case "otf": self = .font("otf", Array("OTTO".utf8))
        default: return nil
        }
    }

    var byteLimit: Int {
        switch self {
        case .style: 1 << 20
        case .script, .json: 8 << 20
        case .svg: SVGArtwork.byteLimit
        case .font: 4 << 20
        case .raster: 16 << 20
        }
    }

    var contentType: String {
        switch self {
        case .style: "text/css; charset=UTF-8"
        case .script: "text/javascript; charset=UTF-8"
        case .json: "application/json"
        case .svg: "image/svg+xml"
        case .raster(let format): "image/\(format)"
        case .font(let format, _): "font/\(format)"
        }
    }

    @concurrent func read(from resource: PreviewResource, path: String, limit: Int) async throws -> Payload {
        let update = try await resource.revalidate(path: path, maxBytes: limit, previous: nil)
        guard let data = update.replacement else { throw WorkspaceError.changedExternally }
        return try await payload(data, version: update.version)
    }

    @concurrent func payload(_ data: Data, version: PreviewResource.AssetVersion) async throws -> Payload {
        try Task.checkCancellation()
        var rasterPixels = 0
        switch self {
        case .style:
            guard let css = String(data: data, encoding: .utf8), !css.utf8.contains(0),
                  !css.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") else {
                throw CocoaError(.fileReadCorruptFile)
            }
        case .script, .json:
            break
        case .svg:
            let validated = try SVGArtwork.webPreviewDocument(data)
            return Payload(data: validated, byteCost: max(data.count, validated.count), rasterPixels: 0, version: version)
        case .raster(let format):
            guard let source = try RasterPreview.source(data),
                  let identifier = CGImageSourceGetType(source),
                  UTType(identifier as String)?.preferredMIMEType == "image/\(format)" else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let count = CGImageSourceGetCount(source)
            guard (1...32).contains(count) else { throw WorkspaceError.tooLarge }
            for index in 0..<count {
                try Task.checkCancellation()
                guard let size = RasterPreview.pixelSize(source, at: index) else { throw WorkspaceError.tooLarge }
                rasterPixels += Int(size.width) * Int(size.height)
                guard rasterPixels <= RasterPreview.pixelLimit else { throw WorkspaceError.tooLarge }
            }
        case .font(_, let signature):
            guard data.starts(with: signature) else { throw CocoaError(.fileReadCorruptFile) }
        }
        return Payload(data: data, byteCost: data.count, rasterPixels: rasterPixels, version: version)
    }
}
